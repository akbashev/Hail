public import AnyLanguageModel
public import HailCore
import DistributedCluster
import Synchronization

extension Agent {
    /// Its reply to `input`, like Foundation Models' `respond(to:)`: ``streamResponse(to:id:generating:)``,
    /// collected. Whoever asks gets only the reply; one that stops waiting stops the turn, as a reader
    /// that stops reading does.
    ///
    /// Asked again with the same `id`, it isn't answered twice: the reply it gave is given again.
    public nonisolated func respond<Input: ContentRepresentable & Codable & Sendable, Output>(
        to input: Input,
        id: InputID = InputID(),
        generating type: Output.Type = Output.self
    ) async throws -> Output
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        try await streamResponse(to: input, id: id, generating: type).collect().content
    }

    @available(*, deprecated, renamed: "respond(to:)")
    public nonisolated func respond<Input: ContentRepresentable & Codable & Sendable, Output>(
        _ input: Input
    ) async throws -> Output
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        try await respond(to: input)
    }

    /// Its response to `input`, as it's made, like Foundation Models' `streamResponse(to:)`: every
    /// update of the turn, read in the reader's own task, and ``ResponseStream/collect()`` for the
    /// reply. A reader that stops reading, or lets go of the stream, stops the turn.
    ///
    /// Asked again with the same `id`, it isn't answered twice: while its turn still runs the agent
    /// is busy with it, and once it replied, its reply is given again.
    public nonisolated func streamResponse<Input: ContentRepresentable & Codable & Sendable, Output>(
        to input: Input,
        id: InputID = InputID(),
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        let one = AsyncThrowingStream<HailCore.Message, any Error> { continuation in
            do {
                continuation.yield(try HailCore.Message(id: id, input))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return streamResponse(to: one, generating: type)
    }

    /// Its response to `inputs`, each anything that can be said to it, as they come: each a message
    /// given at once.
    public nonisolated func streamResponse<Inputs: AsyncSequence & Sendable, Output>(
        to inputs: Inputs,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Inputs.Element: ContentRepresentable,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        let messages = AsyncThrowingStream<HailCore.Message, any Error> { continuation in
            let work = Task {
                do {
                    for try await input in inputs { continuation.yield(try HailCore.Message(input)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
        return streamResponse(to: messages, generating: type)
    }

    /// Its response to `messages`, as they come and as it's made: a stream each way. Each message
    /// is given to it in frames, as a WebSocket's are: it starts, saying what it is; its chunks
    /// follow, all at once or as they come; and it ends. A message given at once is given in its
    /// place among the others; one whose chunks keep coming, such as someone speaking, is given
    /// beside them, so several can arrive at the same time. Once whole, a message opens a turn, or
    /// joins the one running for this stream, and every update of every turn comes back, each with
    /// its turn. One given again under the same id isn't answered twice.
    ///
    /// The stream ends once `messages` has ended, all of it is answered and the agent is idle
    /// again; a reader that stops reading, or lets go of the stream, stops the turn that's running.
    public nonisolated func streamResponse<Messages: AsyncSequence & Sendable, Output>(
        to messages: Messages,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Messages.Element == HailCore.Message,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        let agent = self
        let latest = ResponseStream<Output>.Latest()
        let updates = AsyncThrowingStream<AgentRunUpdate<Output>, any Error> { continuation in
            let turns = Turns()
            // The caller's inbox, on its node: what the agent sends arrives here, and goes on to
            // whoever reads the stream.
            let connection = AgentConnection<Output>(actorSystem: agent.actorSystem) { update in
                continuation.yield(update)
                switch update.event {
                case .responseRecorded(let content, _): latest.set(Response(content: content, turn: update.turn))
                case .idle: turns.ended(update.turn)
                case .runFailed(let error, _): continuation.finish(throwing: error)
                default: break
                }
            }
            // One frame of the message `id`, given to the agent: one for a turn that's ending is
            // held here until the agent is idle after it, and given again.
            let give: @Sendable (Frame, InputID) async throws -> Void = { frame, id in
                var receipt = try await agent.receive(frame, id: id, through: connection)
                while case .later(let ending) = receipt {
                    await turns.over(ending)
                    try Task.checkCancellation()
                    receipt = try await agent.receive(frame, id: id, through: connection)
                }
                if case .taken(let turn) = receipt { turns.sent(turn) }
            }
            // The stream's task: it gives the agent each message's frames, then waits until the
            // agent is idle after the turns they went into. Stopped, it stops the turns.
            let task = Task {
                do {
                    try await withThrowingTaskGroup(of: Void.self) { flowing in
                        for try await message in messages {
                            try await give(.start(message.header), message.id)
                            switch message.body {
                            case .whole(let data):
                                try await give(.chunk(data), message.id)
                                try await give(.end, message.id)
                            case .flowing(let chunks):
                                flowing.addTask {
                                    for try await chunk in chunks() { try await give(.chunk(chunk), message.id) }
                                    try await give(.end, message.id)
                                }
                            }
                        }
                        try await flowing.waitForAll()
                    }
                    // All of it is said: what never became whole is let go.
                    try await agent.saidAll(through: connection)
                    await turns.allOver()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                // The inbox lives as long as the stream: the agent's turns send to it until then.
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                task.cancel()
                turns.stopWaiting()
                // Its reader stopped reading: the turns it opened stop, told from a task of their
                // own, as the stream's is cancelled. One that ended, answered or failed, stops nothing.
                guard case .cancelled = termination else { return }
                Task {
                    try? await agent.saidAll(through: connection)
                    for turn in turns.opened { try? await agent.stop(turn) }
                    withExtendedLifetime(connection) {}
                }
            }
        }
        return ResponseStream(updates: updates, latest: latest)
    }

    /// The turns a stream's messages went into: which the agent took them in, which it's idle
    /// after, and who waits for one to be over.
    final class Turns: Sendable {
        private struct State {
            var sent: Set<TurnID> = []
            var over: Set<TurnID> = []
            var stopped = false
            var waiting: [(isOver: @Sendable (Set<TurnID>, Set<TurnID>) -> Bool, resume: CheckedContinuation<Void, Never>)] = []
        }

        private let state = Mutex(State())

        /// The turns taken so far, for stopping them when the stream's reader stops reading.
        var opened: Set<TurnID> { state.withLock { $0.sent } }

        func sent(_ turn: TurnID) { state.withLock { _ = $0.sent.insert(turn) } }

        /// The agent is idle after `turn`.
        func ended(_ turn: TurnID) {
            let ready = state.withLock { state in
                state.over.insert(turn)
                let (sent, over) = (state.sent, state.over)
                let ready = state.waiting.filter { $0.isOver(sent, over) }
                state.waiting.removeAll { $0.isOver(sent, over) }
                return ready
            }
            for waiter in ready { waiter.resume.resume() }
        }

        /// Nothing waits any more: the stream is over.
        func stopWaiting() {
            let waiting = state.withLock { state in
                state.stopped = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume.resume() }
        }

        /// Returns once the agent is idle after `turn`.
        func over(_ turn: TurnID) async { await wait { _, over in over.contains(turn) } }

        /// Returns once the agent is idle after every turn taken.
        func allOver() async { await wait { sent, over in sent.isSubset(of: over) } }

        private func wait(until isOver: @escaping @Sendable (Set<TurnID>, Set<TurnID>) -> Bool) async {
            await withCheckedContinuation { continuation in
                let already = state.withLock { state in
                    if state.stopped || isOver(state.sent, state.over) { return true }
                    state.waiting.append((isOver, continuation))
                    return false
                }
                if already { continuation.resume() }
            }
        }
    }

    /// What a response comes to: the reply, and the turn that gave it.
    public struct Response<Output: Sendable>: Sendable {
        public let content: Output
        public let turn: TurnID
    }

    /// A response, as it's made: everything its turns do, in order, each update with its turn.
    public struct ResponseStream<Output>: AsyncSequence, Sendable
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        public typealias Element = AgentRunUpdate<Output>
        public typealias AsyncIterator = AsyncThrowingStream<AgentRunUpdate<Output>, any Error>.Iterator

        let updates: AsyncThrowingStream<AgentRunUpdate<Output>, any Error>
        let latest: Latest

        public func makeAsyncIterator() -> AsyncIterator { updates.makeAsyncIterator() }

        /// The response, once the stream has ended: the last reply, and the turn that gave it.
        public func collect() async throws -> Response<Output> {
            for try await _ in updates {}
            guard let response = latest.response else {
                throw AgentRuntimeError.modelMisbehavior("The response ended without a reply")
            }
            return response
        }

        /// The last reply to arrive.
        final class Latest: Sendable {
            private let reply = Mutex<Response<Output>?>(nil)
            var response: Response<Output>? { reply.withLock { $0 } }
            func set(_ response: Response<Output>) { reply.withLock { $0 = response } }
        }
    }
}

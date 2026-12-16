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
        let one = AsyncStream<Input> { continuation in
            continuation.yield(input)
            continuation.finish()
        }
        return stream(to: one, generating: type) { _ in id }
    }

    /// Its response to `inputs`, each under its own id: one given again, as when whoever feeds the
    /// stream starts over, isn't answered twice.
    public nonisolated func streamResponse<Inputs: AsyncSequence & Sendable, Output>(
        to inputs: Inputs,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Inputs.Element: FrameRepresentable & Identifiable,
        Inputs.Element.ID == InputID,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        stream(to: inputs, generating: type) { $0.id }
    }

    /// Its response to `inputs`, as they come and as it's made: a stream each way. Each input opens
    /// a turn, or joins the one running for this stream, and every update of every turn comes back,
    /// each with its turn. The stream ends once `inputs` has ended, all of it is answered and the
    /// agent is idle again; a reader that stops reading, or lets go of the stream, stops the turn
    /// that's running.
    public nonisolated func streamResponse<Inputs: AsyncSequence & Sendable, Output>(
        to inputs: Inputs,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Inputs.Element: FrameRepresentable,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        stream(to: inputs, generating: type) { _ in InputID() }
    }

    /// The stream behind every form: each input given to the agent as its frame, under the id `id`
    /// says it has.
    private nonisolated func stream<Inputs: AsyncSequence & Sendable, Output>(
        to inputs: Inputs,
        generating type: Output.Type,
        id: @escaping @Sendable (Inputs.Element) -> InputID
    ) -> ResponseStream<Output>
    where
        Inputs.Element: FrameRepresentable,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        let agent = self
        let latest = ResponseStream<Output>.Latest()
        let updates = AsyncThrowingStream<AgentRunUpdate<Output>, any Error> { continuation in
            let (idles, idle) = AsyncStream.makeStream(of: TurnID.self)
            // The caller's inbox, on its node: what the agent sends arrives here, and goes on to
            // whoever reads the stream.
            let connection = AgentConnection<Output>(actorSystem: agent.actorSystem) { update in
                continuation.yield(update)
                switch update.event {
                case .responseRecorded(let content, _): latest.set(Response(content: content, turn: update.turn))
                case .idle: idle.yield(update.turn)
                case .runFailed(let error, _): continuation.finish(throwing: error)
                default: break
                }
            }
            // The stream's one task: it gives the agent each input, in order, then waits until the
            // agent is idle after the turns they went into. An input for a turn that's ending is
            // held here until the agent is idle after it, and given again. Stopped, it stops the
            // turns.
            let opened = OpenedTurns()
            let task = Task {
                var sent: Set<TurnID> = []
                var over: Set<TurnID> = []
                var idling = idles.makeAsyncIterator()
                do {
                    for try await input in inputs {
                        let id = id(input)
                        // Its frame is what's sent: that crosses to the agent, whatever gave it.
                        let input = try input.frame
                        var receipt = try await agent.receive(input, id: id, through: connection)
                        while case .later(let ending) = receipt {
                            while !over.contains(ending), let turn = await idling.next() { over.insert(turn) }
                            try Task.checkCancellation()
                            receipt = try await agent.receive(input, id: id, through: connection)
                        }
                        if case .taken(let turn) = receipt {
                            sent.insert(turn)
                            opened.add(turn)
                        }
                    }
                    // All of it is said: what was arriving in pieces has ended.
                    try await agent.saidAll(through: connection)
                    while !sent.isSubset(of: over), let turn = await idling.next() { over.insert(turn) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                // The inbox lives as long as the stream: the agent's turns send to it until then.
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                task.cancel()
                // Its reader stopped reading: the turns it opened stop, told from a task of their
                // own, as the stream's is cancelled. One that ended, answered or failed, stops nothing.
                guard case .cancelled = termination else { return }
                Task {
                    try? await agent.saidAll(through: connection)
                    for turn in opened.turns { try? await agent.stop(turn) }
                    withExtendedLifetime(connection) {}
                }
            }
        }
        return ResponseStream(updates: updates, latest: latest)
    }

    /// The turns a stream's inputs went into, for stopping them when its reader stops reading.
    final class OpenedTurns: Sendable {
        private let opened = Mutex<Set<TurnID>>([])
        func add(_ turn: TurnID) { opened.withLock { _ = $0.insert(turn) } }
        var turns: Set<TurnID> { opened.withLock { $0 } }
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

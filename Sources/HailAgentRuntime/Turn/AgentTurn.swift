import AnyLanguageModel
import Distributed
import DistributedCluster
import HailCore

/// What became of something said to a turn that's running: it joined the turn, or the turn had
/// settled on its answer, and it's for the next.
enum Joining: Codable, Sendable, Equatable {
    case joined
    case settled
}

/// One of an agent's turns, while it runs: on the agent's node, made by the agent as the turn opens
/// and gone once it's over. Everything about the turn comes to it, as what it's sent: more said by
/// whoever it answers, the model's answer, which it settles on or asks again for, and being
/// stopped. Everything it does goes to its caller from it, in order, as much at once as waited
/// while the caller took the last: the turn never waits on its caller.
///
/// The journal stays the agent's: the turn has the agent record what happens, and keeps no history
/// of its own.
distributed actor AgentTurn<Output>
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
    typealias ActorSystem = ClusterSystem

    /// The loop that answers the turn: sending what it does to `relay`, and settling with the turn
    /// on each answer its model gives.
    typealias Answering =
        @Sendable (
            _ relay: AgentConnection<Output>,
            _ settle: @escaping @Sendable (_ heard: Int) async -> Settling
        ) async throws -> Void

    /// Whether more said to it joins it: while its model is asked, it does; once it's settled on an
    /// answer, nothing more does.
    private enum Phase {
        case asking
        case settled
    }

    /// How a part of the turn's work ended.
    private enum Ending: Sendable {
        case answered(Result<Void, any Error>)
        case stopped
        case sent
    }

    private let turn: TurnID
    private let caller: AgentConnection<Output>
    private let record: @Sendable (AgentEvent) async throws(AgentRuntimeError) -> Void
    private let answering: Answering

    private var phase = Phase.asking
    /// How often more was said in it, as its history records it.
    private var said: Int
    /// How much of what was said is being recorded now, and who waits for none to be.
    private var recording = 0
    private var settling: [CheckedContinuation<Void, Never>] = []
    private var outbox = Outbox<Output>()
    /// Tells the sender something waits for the caller; finished once nothing more will.
    private let waits: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    /// Tells the turn to stop.
    private let stops: AsyncStream<Void>
    private let stopping: AsyncStream<Void>.Continuation

    init(
        actorSystem: ClusterSystem,
        turn: TurnID,
        caller: AgentConnection<Output>,
        said: Int,
        record: @escaping @Sendable (AgentEvent) async throws(AgentRuntimeError) -> Void,
        answering: @escaping Answering
    ) {
        self.actorSystem = actorSystem
        self.turn = turn
        self.caller = caller
        self.said = said
        self.record = record
        self.answering = answering
        (waits, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        (stops, stopping) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Answers the turn: its loop, and the sending of what it does to its caller, side by side. It
    /// returns once the loop is over and all it did has reached the caller, throwing what the turn
    /// ended with. A caller that can't be sent to ends it: the sending fails, which cancels the
    /// loop, and the turn throws what the sending failed with.
    distributed func run() async throws {
        // The loop sends here, on this node: each update a local call that hands it to the outbox.
        let relay = AgentConnection<Output>(actorSystem: actorSystem) { update in
            await self.deliver(update)
        }
        let (answering, waits, wake, stops) = (answering, waits, wake, stops)
        let answered = try await withThrowingTaskGroup(of: Ending.self) { work -> Result<Void, any Error> in
            work.addTask {
                // The loop, until it's over or the turn is stopped, which cancels it.
                let answered = await withTaskGroup(of: Ending.self) { loop -> Result<Void, any Error> in
                    loop.addTask {
                        do {
                            try await answering(relay) { heard in await self.settle(heard) }
                            return .answered(.success(()))
                        } catch {
                            return .answered(.failure(error))
                        }
                    }
                    loop.addTask {
                        for await _ in stops { return .stopped }
                        return .stopped
                    }
                    var result = Result<Void, any Error>.failure(CancellationError())
                    for await ending in loop {
                        if case .answered(let answered) = ending { result = answered }
                        loop.cancelAll()
                    }
                    return result
                }
                // Nothing more will wait for the caller: the sender sends what does, and is done.
                wake.finish()
                return .answered(answered)
            }
            work.addTask {
                for await _ in waits { try await self.sendWaiting() }
                try await self.sendWaiting()
                return .sent
            }
            var result = Result<Void, any Error>.failure(CancellationError())
            for try await ending in work {
                if case .answered(let answered) = ending { result = answered }
            }
            return result
        }
        try answered.get()
    }

    /// Stops the turn: its loop is cancelled, and it ends cancelled.
    distributed func stop() {
        stopping.yield()
    }

    /// More said by whoever the turn answers: it joins the turn while it's asking its model, its
    /// model reading it when it's asked next; once the turn has settled on an answer, it's for the
    /// next turn.
    distributed func said(_ input: AgentHistory.Input) async throws -> Joining {
        guard case .asking = phase else { return .settled }
        recording += 1
        defer {
            recording -= 1
            if recording == 0 {
                for waiting in settling { waiting.resume() }
                settling = []
            }
        }
        try await record(.history(.said(input)))
        said += 1
        deliver(AgentRunUpdate(turn: turn, event: .received(input, at: input.at)))
        return .joined
    }

    /// The model has an answer, asked with `heard` of what was said in the turn: once all said is
    /// recorded, it's settled, nothing more joining the turn, or there's more, and it's asked again.
    distributed func settle(_ heard: Int) async -> Settling {
        // Nothing is awaited between the last recording and the answer: what's said meanwhile is
        // counted, or finds the turn settled.
        while recording > 0 {
            await withCheckedContinuation { settling.append($0) }
        }
        guard said == heard else { return .heardMore(said) }
        phase = .settled
        return .answer
    }

    /// `update`, for the caller: it waits behind what came before it, and goes when it can.
    distributed func deliver(_ update: AgentRunUpdate<Output>) {
        outbox.add(update)
        wake.yield()
    }

    /// Sends what's waiting to the caller, all at once, until nothing is, throwing when the caller
    /// can't be sent to.
    distributed func sendWaiting() async throws {
        while true {
            let waiting = outbox.take()
            guard !waiting.isEmpty else { return }
            try await caller.broadcast(waiting)
        }
    }
}

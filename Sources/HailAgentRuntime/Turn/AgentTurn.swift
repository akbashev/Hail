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
/// whoever it answers, and the model's answer, which it settles on or asks again for. Everything it
/// does goes to its caller from it, in order, as much at once as waited while the caller took the
/// last: the turn never waits on its caller.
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

    private let turn: TurnID
    private let caller: AgentConnection<Output>
    private let record: @Sendable (AgentEvent) async throws(AgentRuntimeError) -> Void
    private let answering: Answering

    private var phase = Phase.asking
    /// How often more was said in it, as its history records it.
    private var said: Int
    /// The last of what was said being recorded: what's said after waits for it, and settling for
    /// all of it.
    private var recording: Task<Void, any Error>?
    private var outbox = Outbox<Output>()
    /// What's waiting going to its caller, while it does.
    private var sending: Task<Void, Never>?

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
    }

    /// Answers the turn. It returns once all it did has reached its caller, throwing what the turn
    /// ended with; cancelled, it stops the turn.
    distributed func run() async throws {
        // The loop sends here, on this node: each update a local call that hands it to the outbox.
        let relay = AgentConnection<Output>(actorSystem: actorSystem) { update in
            await self.deliver(update)
        }
        do {
            try await answering(relay) { heard in await self.settle(heard) }
        } catch {
            await delivered()
            throw error
        }
        await delivered()
    }

    /// More said by whoever the turn answers: it joins the turn while it's asking its model, its
    /// model reading it when it's asked next; once the turn has settled on an answer, it's for the
    /// next turn.
    distributed func said(_ input: AgentHistory.Input) async throws -> Joining {
        guard case .asking = phase else { return .settled }
        let before = recording
        let recorded = Task {
            _ = try? await before?.value
            try await record(.history(.said(input)))
            said += 1
            outbox.add(AgentRunUpdate(turn: turn, event: .received(input, at: input.at)))
            send()
        }
        recording = recorded
        try await recorded.value
        return .joined
    }

    /// The model has an answer, asked with `heard` of what was said in the turn: once all said is
    /// recorded, it's settled, nothing more joining the turn, or there's more, and it's asked again.
    distributed func settle(_ heard: Int) async -> Settling {
        // Nothing is awaited between the last recording and the answer: what's said meanwhile is
        // counted, or finds the turn settled.
        while let pending = recording {
            _ = try? await pending.value
            if recording == pending { recording = nil }
        }
        guard said == heard else { return .heardMore(said) }
        phase = .settled
        return .answer
    }

    /// `update`, for the caller: it waits behind what came before it, and goes when it can.
    distributed func deliver(_ update: AgentRunUpdate<Output>) {
        outbox.add(update)
        send()
    }

    /// Sends what's waiting to the caller, all at once, while anything is: one send at a time, in
    /// order. A caller that stopped listening misses what it isn't sent; the turn goes on.
    private func send() {
        guard sending == nil else { return }
        sending = Task {
            while true {
                let waiting = outbox.take()
                guard !waiting.isEmpty else {
                    sending = nil
                    return
                }
                try? await caller.broadcast(waiting)
            }
        }
    }

    /// Returns once nothing is waiting for the caller.
    private func delivered() async {
        while let current = sending { await current.value }
    }
}

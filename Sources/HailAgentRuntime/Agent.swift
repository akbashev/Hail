import AnyLanguageModel
public import Distributed
public import DistributedCluster
public import DistributedActorSequence
public import EventSourcing
public import HailCore
import HailModelRuntime
import Logging
import ScopedEffect
public import VirtualActors

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

// MARK: - Agent

/// Explicit result of an attempted passivation.
///
/// The active-agent index is only a liveness projection, so an index outage
/// must not prevent the actor from passivating. `deferred` remains in the
/// public enum for source compatibility with older callers; current runtime
/// code does not use it for directory failures.
public enum AgentDeactivationResult: Sendable, Equatable {
    case active
    case deactivated
    case deferred(String)
}

@EventSourced
@VirtualActor
@DistributedSequence
public distributed actor Agent {
    public typealias Event = AgentEvent
    public typealias ActorSystem = ClusterSystem
    /// What it does, as it does it, whoever started its turns: read from any node, as
    /// `for try await activity in agent`. Not kept: a reader is told what happens while it reads.
    public typealias Element = AgentActivity
    public typealias State = AgentState
    /// An agent is activated by identity alone. Its configuration is a host
    /// policy derived from that identity (see
    /// ``AgentRuntimePlugin/SpawnConfigProvider``), so every caller that
    /// addresses the agent activates the same agent, whoever gets there first.

    // Event-sourced state. All mutations happen through `handleEvent`, which
    // delegates to `AgentState.apply(_:)`. Public as an
    // `EventSourced` protocol witness — do not mutate directly.
    public var state: AgentState

    /// Snapshot policy selected by the spawn configuration and interpreted by the
    /// embedding runtime at activation.
    /// Snapshots are a best-effort replay optimization; the journal remains
    /// the source of truth.
    public let snapshotting: Snapshotting<AgentEvent, AgentState>

    // Convenience accessors for the event-sourced state.
    var role: Role { state.agentID.role }
    var contextID: AgentContextID { state.agentID.contextID }

    // Durable definition plus activation-resolved host capabilities.
    /// The agent's configuration, loaded from the definition journal at
    /// activation (the journal is the truth; nothing caches it). A revived
    /// agent picks up edits made while it was passivated.
    let definition: AgentDefinition
    /// Resolved by the host workspace provider for this activation; never
    /// persisted.
    let workspace: AgentWorkspace
    let agentDirectoryID: AgentDirectoryID
    let interruptedTurns: InterruptedTurns
    /// The host's configuration for this agent's identity. Kept so
    /// ``shouldDeactivate()`` can restore its active-index entry when a turn
    /// starts mid-deactivation — registration otherwise happens only on
    /// activation.
    let spawnConfig: AgentSpawnConfig
    private let _agentID: AgentID

    /// The actor's identity, for observers mapping receptionist guests back to
    /// agent IDs (e.g. the `AgentObserver`).
    public distributed var agentID: AgentID { _agentID }

    /// What it's doing now. Distributed actors are reentrant, so while one turn awaits the model
    /// another `stream`/`respond` could start a second turn over the same history: one asked while
    /// it isn't idle says it's busy, and whoever asked decides what to do.
    private var currentStatus = AgentStatus.idle
    /// The turn it's answering, while it is.
    private var current: CurrentTurn?
    /// The agent's session, between turns: its scopes, as the last turn left them, for the next
    /// to continue in. A turn holds it while it runs.
    private var session: AgentSession?

    /// The agent `id`: who it is is the id it's asked for by, as its host names its agents, and
    /// nothing else says so. One asked for by an id that's no agent's isn't an agent.
    public init(actorSystem: ClusterSystem, id: VirtualActorID) async throws {
        guard let agentID = actorSystem.agentRuntime.naming.agentID(id) else {
            throw AgentRuntimeError.infrastructureFailure("`\(id.rawValue)` is no agent's id")
        }
        self.actorSystem = actorSystem
        self._agentID = agentID
        self.state = AgentState(agentID: agentID)
        let spawnConfig = try await actorSystem.agentRuntime.spawnConfig(for: agentID)
        self.snapshotting = await actorSystem.agentRuntime.snapshotting(for: spawnConfig)
        let workspace = try await actorSystem.agentRuntime.workspace(for: spawnConfig)
        // Configuration is supplied by the embedding host. Hail neither knows
        // nor assumes where definitions are persisted.
        let definition = try await actorSystem.agentRuntime.definition(for: spawnConfig)
        self.definition = definition
        self.workspace = workspace
        self.agentDirectoryID = spawnConfig.agentDirectoryID
        self.interruptedTurns = spawnConfig.interruptedTurns
        self.spawnConfig = spawnConfig

        // The virtual actor and its event-sourced state share one canonical
        // identity. A separate persistence key could drift and revive the same
        // logical agent with different history.
        try await actorSystem.journal.register(actor: self, with: agentID.rawValue)

        do {
            try await actorSystem.agentRuntime.register(
                entry: AgentDirectoryEntry(
                    agentID: agentID,
                    definition: definition,
                    spawnConfig: spawnConfig
                )
            )
        } catch {
            // The active-agent index is a disposable liveness projection. It
            // must never prevent a durable agent from activating after a
            // singleton restart or temporary directory outage.
            actorSystem.log.warning(
                "Active agent index unavailable during activation",
                metadata: [
                    "agentID": .string(agentID.rawValue),
                    "error": .string(String(describing: error)),
                ]
            )
        }

        // After replay, a turn that started but never closed was cut off by the crash. The host's
        // policy says whether the agent finishes it or closes it for its driver.
        self.state.normalizeAfterReplay()
        if let turn = state.history.open {
            switch interruptedTurns {
            case .resume:
                // No one asked for it again: what it does goes nowhere.
                let nowhere = AgentConnection<String>(actorSystem: actorSystem) { _ in }
                Task {
                    do {
                        try await self.begin(
                            turn.input.content, opening: .resumed(turn), turn: turn.id, through: nowhere
                        ).task.value
                    } catch {
                        actorSystem.log.error(
                            "Interrupted turn replay failed",
                            metadata: [
                                "agentID": .string(agentID.rawValue),
                                "error": .string(String(describing: error)),
                            ]
                        )
                    }
                }
            case .close:
                try await emit(event: .history(.interrupted(at: Date())))
            }
        }

        // The receptionist stores only the actor ID and watches termination by
        // ID, so this registration never pins the actor: it is cleaned up
        // automatically when the actor deinits, and re-registered on respawn.
        await actorSystem.receptionist.checkIn(self, with: Self.agentKey)
    }

    /// The idle sweep's question. Refuses while a turn is in flight — the
    /// question can run mid-suspension of an async turn (reentrancy), so the
    /// answer rests on the journaled domain state (`activeTurn`), never on
    /// mailbox ordering. On accept it also ends the activity stream: parked
    /// subscribers resume with `nil`, their iterations finish, and the
    /// references that would otherwise pin this instance are dropped.
    ///
    /// Acceptance unregisters from the active-agent index, so
    /// `list_agents` stops reporting a passivated agent. The index is only a
    /// discovery projection; it is not consulted when addressing an agent,
    /// and its availability never controls actor lifecycle. Both actions run
    /// before the final `isWorking` re-check; a turn that slips in mid-way
    /// restores the registration.
    public func deactivationResult() async -> AgentDeactivationResult {
        guard !self.isWorking else { return .active }
        do {
            try await actorSystem.agentRuntime.unregister(agentID: state.agentID)
        } catch {
            actorSystem.log.warning(
                "Active agent index unavailable during passivation",
                metadata: [
                    "agentID": .string(state.agentID.rawValue),
                    "error": .string(String(describing: error)),
                ]
            )
        }
        // Both calls above suspend and this actor is reentrant: a turn that
        // started during either window must not be torn down. The eviction is
        // harmless — the next turn rebuilds the endpoint cold from the
        // journaled session — but an active-index removal must be undone when
        // possible, since registration otherwise happens only on activation.
        // Only after this final check is the commit below (waiter flush +
        // accept) safe.
        guard !self.isWorking else {
            do {
                try await actorSystem.agentRuntime.register(
                    entry: AgentDirectoryEntry(
                        agentID: state.agentID,
                        definition: definition,
                        spawnConfig: spawnConfig
                    )
                )
            } catch {
                actorSystem.log.error(
                    "Failed to restore active agent index entry",
                    metadata: [
                        "agentID": .string(state.agentID.rawValue),
                        "error": .string(String(describing: error)),
                    ]
                )
            }
            return .active
        }
        // Let go, its continuation finishes its readers: they read it again once it's woken.
        return .deactivated
    }

    /// Compatibility projection for lifecycle callers that only need the
    /// accepted/deferred bit. New code should use ``deactivationResult()``.
    public func shouldDeactivate() async -> Bool {
        if case .deactivated = await deactivationResult() { return true }
        return false
    }

    /// Who said what to the agent, and its work on each: the history hosts read.
    public distributed func history() -> AgentHistory {
        state.history
    }

    public distributed var persistentAgentID: String {
        state.agentID.rawValue
    }

    /// Durable model consumption for dashboards and operators. This is a
    /// projection of journaled request events and is never included in prompts.
    public distributed var usageSummary: AgentUsageSummary {
        state.usageSummary
    }

    /// Latest provider-reported context occupancy for this agent.
    public distributed var latestContextUsage: ContextUsage? {
        state.latestContextUsage
    }

    /// Recent durable model requests for a dashboard. Complete history can be
    /// projected from journal events with ``AgentJournalReader``.
    public distributed var modelRequests: [ModelRequestRecord] {
        state.modelRequests
    }

    /// Coarse current state for operators; streamed text and reasoning remain
    /// available through the activity sequence.
    public distributed var statusSnapshot: AgentStatusSnapshot {
        return AgentStatusSnapshot(
            agentID: state.agentID,
            state: state.runtimeState,
            contextUsage: state.latestContextUsage
        )
    }

    /// A consistent, read-only diagnostics projection for context commands and
    /// operator dashboards. It is assembled inside the event-sourced actor so
    /// all values describe the same state revision.
    public distributed var contextSnapshot: AgentContextSnapshot {
        return AgentContextSnapshot(
            agentID: state.agentID,
            state: state.runtimeState,
            contextUsage: state.latestContextUsage,
            usageSummary: state.usageSummary,
            recentModelRequestCount: state.modelRequests.count,
            historyTurnCount: state.history.closed.count + (state.history.open == nil ? 0 : 1),
            hasContextSummary: state.history.earlier != nil
        )
    }

    // MARK: - Distributed API

    /// Something given to the agent through `connection`, its caller's inbox: it opens a turn, or
    /// joins the one the agent is answering through that connection. It returns as soon as the agent
    /// has it, with the turn it's in: everything the turn does arrives on `connection`, its end
    /// among it. Given through another connection while the agent answers, it's refused, as the
    /// agent's busy. Callers use ``streamResponse(to:generating:)`` or ``respond(to:)``.
    ///
    /// The agent keeps nothing waiting. Given through the connection of a turn that has its answer
    /// and is ending, it isn't taken: it's for the next turn, and is given again once the agent says
    /// it's idle after this one.
    ///
    /// `id` is what its caller calls the input. Given again under an id the history has, it's the
    /// same input, and isn't answered twice: while its turn still runs, the agent is busy with it,
    /// for whoever opened it; once it replied, its reply is sent again, with all the turn was given,
    /// and that the agent is idle.
    /// One that failed, or was cut off, is answered anew. A turn answers whoever opened it, and no
    /// one takes it over.
    distributed func receive<Output>(
        _ frame: Frame,
        id: InputID,
        through connection: AgentConnection<Output>
    ) async throws -> Receipt
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        var note = Arriving.collected
        if case .start(let header) = frame {
            switch state.history.place(of: id) {
            case .open?:
                // Its turn is running, for whoever opened it: asked again once it's over, it has its reply.
                throw AgentRuntimeError.busy(.responding)
            case .closed(let closed)?:
                if case .replied(let reply) = closed.outcome {
                    let content = try reply.content.value(as: Output.self)
                    // With everything the turn was given, so its caller knows what the reply answers.
                    let given =
                        [closed.input] + closed.steps.compactMap { if case .said(let more) = $0 { more } else { nil } }
                    try await connection.broadcast(
                        given.map { AgentRunUpdate(turn: closed.id, event: .received($0, at: $0.at)) } + [
                            AgentRunUpdate(turn: closed.id, event: .responseRecorded(content: content, at: reply.at)),
                            AgentRunUpdate(turn: closed.id, event: .runCompleted(at: reply.at)),
                            AgentRunUpdate(turn: closed.id, event: .idle(at: Date())),
                        ])
                    // The rest of it, as it's given again, is let by.
                    note = .answered(in: closed.id)
                }
            case nil:
                break
            }
            // Sound is heard as it comes, by a turn's own connection, or while it's idle: each thing
            // heard opens a turn by itself, so its giver is promised the first as it starts.
            if case .collected = note, header.mediaType.needs == .hear {
                if current?.connection != connection.id, case .busy(let busy) = currentStatus {
                    throw AgentRuntimeError.busy(busy)
                }
                note = .heard(next: TurnID())
            }
        }
        let heard = { if case .heard = note { true } else { false } }()
        let step = try incoming.take(frame, id: id, through: connection.id, note: note) { _ in heard }
        switch step {
        case .started(let note, let chunks?):
            // Someone speaking, as they speak: the model that hears takes it as it comes.
            if case .start(let header) = frame {
                Task { await self.hear(chunks, of: header, as: id, through: connection) }
            }
            return note.receipt
        case .started(let note, nil), .more(let note), .ended(let note):
            return note.receipt
        case .whole(_, .answered(let turn)), .whole(_, .heard(let turn)):
            incoming.done(id)
            return .taken(in: turn)
        case .whole(let message, .collected):
            let body = try Content(message.bytes, of: message.header.mediaType)
            let said = AgentHistory.Input(id: id, content: Self.said(body, about: message.header.about), at: Date())
            // Work first, when there's any: a part one of the agent's models takes before the one
            // that answers, such as a voice message its model that hears takes, is put in words.
            // Until then nothing is in the history: what's recorded is the text, as if it had been
            // typed.
            let models = try await actorSystem.agentRuntime.models(for: state.agentID)
            let receipt: Receipt
            if let wording, wording.connection == connection.id {
                // Something said through this connection is still being put in words: this comes after it.
                receipt = word(said, with: models, after: wording, through: connection)
            } else if Self.work(on: said, with: models).isEmpty {
                receipt = try await take(said, through: connection)
            } else {
                if current?.connection != connection.id, case .busy(let busy) = currentStatus {
                    throw AgentRuntimeError.busy(busy)
                }
                receipt = word(said, with: models, after: nil, through: connection)
            }
            // To be taken later, its end is given again: it's kept, whole, until then.
            if case .later = receipt { return receipt }
            incoming.done(id)
            return receipt
        }
    }

    /// What's said, after what's said about it: one input, as the agent reads it.
    private static func said(_ body: Content, about: GeneratedContent?) -> Content {
        about.map { Content(.structured($0)).appending(body) } ?? body
    }

    /// What's said, as text, opens a turn or joins the one the agent is answering through
    /// `connection`: what the agent does with anything typed.
    private func take<Output>(
        _ said: AgentHistory.Input, turn id: TurnID = TurnID(), through connection: AgentConnection<Output>
    ) async throws -> Receipt
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        // One at a time: messages can become whole at the same moment, and the one after joins the
        // turn the one before opened, once it has.
        let before = taking
        let task = Task {
            _ = await before?.result
            return try await self.takeNext(said, turn: id, through: connection)
        }
        taking = task
        return try await task.value
    }

    /// What's being taken, while something is: what's whole after it waits for it.
    private var taking: Task<Receipt, any Error>?

    private func takeNext<Output>(
        _ said: AgentHistory.Input, turn id: TurnID, through connection: AgentConnection<Output>
    ) async throws -> Receipt
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        if let turn = current, turn.connection == connection.id {
            switch try await turn.said(said) {
            case .joined: return .taken(in: turn.turn)
            case .settled: return .later(after: turn.turn)
            }
        }
        return .taken(in: try await begin(said.content, opening: .received(said), turn: id, through: connection).turn)
    }

    /// The parts of `said` one of `models` takes before the one that answers, each with its model.
    private static func work(on said: AgentHistory.Input, with models: NonEmpty<[Model]>) -> [(part: Int, model: Model)] {
        let answering = models.model(for: .text)
        return said.content.parts.enumerated().compactMap { index, part in
            guard part.needs != .text, let model = models.model(for: part.needs), model != answering else { return nil }
            return (index, model)
        }
    }

    /// What's being put in words for a connection, before the agent takes it: the turn it opens or
    /// joins, and the work, each thing said after the one before it.
    private struct Wording {
        let connection: ClusterSystem.ActorID
        let turn: TurnID
        let count: Int
        let task: Task<Void, Never>
    }

    /// Puts `said` in words, after what's still being put in words for the connection, and then
    /// takes it as text. It returns at once, with the turn the text will be in. One that can't be
    /// put in words is told to its caller as a failed run.
    private func word<Output>(
        _ said: AgentHistory.Input, with models: NonEmpty<[Model]>, after earlier: Wording?,
        through connection: AgentConnection<Output>
    ) -> Receipt
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        let turn = earlier?.turn ?? current.flatMap { $0.connection == connection.id ? $0.turn : nil } ?? TurnID()
        let count = (earlier?.count ?? 0) + 1
        let task = Task {
            await earlier?.task.value
            do {
                let text = try await self.inWords(said, with: models)
                // A turn that settled meanwhile is over first: the text opens the next.
                if case .later = try await self.take(text, turn: turn, through: connection) {
                    _ = await self.current?.task.result
                    _ = try await self.take(text, through: connection)
                }
            } catch {
                let failure = Self.mapEndpointDependencyError(error)
                try? await connection.broadcast([
                    AgentRunUpdate(turn: turn, event: .runFailed(error: failure, at: Date())),
                    AgentRunUpdate(turn: turn, event: .idle(at: Date())),
                ])
            }
            if self.wording?.count == count { self.wording = nil }
        }
        wording = Wording(connection: connection.id, turn: turn, count: count, task: task)
        return .taken(in: turn)
    }

    /// `said` as text: each part one of `models` takes before the one that answers is that model's
    /// words, in the part's place. The model is given what was said beside the part, so it knows
    /// what it's asked about.
    ///
    /// A voice message that can't be heard fails: it was what was said, and nothing is left to
    /// answer. An image or a file that can't be put in words doesn't: the model that answers is
    /// told so in its place, and answers the rest.
    private func inWords(_ said: AgentHistory.Input, with models: NonEmpty<[Model]>) async throws(AgentRuntimeError)
        -> AgentHistory.Input
    {
        var parts = Array(said.content.parts)
        let beside = parts.filter { $0.needs == .text }
        for (index, model) in Self.work(on: said, with: models) {
            let asked = Content(NonEmpty<[Part]>(parts[index]).appending(contentsOf: beside))
            do throws(AgentRuntimeError) {
                // A voice message is heard by the model that hears; anything else is asked of the
                // model, with what was said beside it.
                if case .audio(let audio) = parts[index] {
                    parts[index] = .text(try await heard(audio, by: model))
                } else {
                    parts[index] = .text(try await words(for: asked, by: model))
                }
            } catch {
                guard let note = Self.note(forFailed: parts[index]) else { throw error }
                parts[index] = .text(note)
            }
        }
        do {
            return AgentHistory.Input(id: said.id, content: Content(try NonEmpty(parts)), at: said.at)
        } catch {
            throw .infrastructureFailure("What was said has no parts")
        }
    }

    /// What the model that answers is told in place of `part`, which couldn't be put in words: none
    /// for a voice message, whose failure fails what was said.
    private static func note(forFailed part: Part) -> Text? {
        switch part {
        case .image: try? Text("[An image was sent here, which couldn't be seen.]")
        case .file: try? Text("[A file was sent here, which couldn't be read.]")
        case .audio, .text, .structured: nil
        }
    }

    /// What's said in `audio`, as `model` hears it.
    private func heard(_ audio: Media<AudioFormat>, by model: Model) async throws(AgentRuntimeError) -> Text {
        do {
            return try await actorSystem.agentRuntime.hearing(for: model.id.identifier, agentID: state.agentID)
                .transcribe(audio)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .modelMisbehavior("\(model.id) couldn't hear it: \(error)")
        }
    }

    /// What `model` answers `content` with, in words: one request, with no tools.
    private func words(for content: Content, by model: Model) async throws(AgentRuntimeError) -> Text {
        let endpoint: any ModelEndpoint
        do {
            endpoint = try await actorSystem.agentRuntime.endpoint(
                for: model.id.identifier, agentID: state.agentID, reasoningEffort: model.reasoningEffort,
                contextWindow: model.contextWindow)
        } catch {
            throw Self.mapEndpointDependencyError(error)
        }
        let events = endpoint.stream(
            request: ModelRequest(input: (), entries: [.prompt(content)]), tools: [], authority: NoEffects(),
            generating: String.self, purpose: .generation)
        for await event in events {
            switch event {
            case .generated(let words):
                do {
                    return try Text(words)
                } catch {
                    throw .modelMisbehavior("\(model.id) answered with no words.")
                }
            case .failed(let error):
                throw .modelMisbehavior("\(model.id) failed: \(error)")
            default:
                continue
            }
        }
        throw Task.isCancelled ? .cancelled : .modelMisbehavior("\(model.id) gave no answer.")
    }

    /// Stops `turn`, if it's the one it's answering: it ends cancelled.
    distributed func stop(_ turn: TurnID) async throws {
        if let current, current.turn == turn { try await current.stop() }
    }

    /// What became of something given to the agent: it's in a turn; or it's for the next one, to be
    /// given again once the agent is idle after the turn that's ending.
    enum Receipt: Codable, Sendable, Equatable {
        case taken(in: TurnID)
        case later(after: TurnID)
        /// A frame of a message that isn't whole yet: nothing is taken until it is.
        case arriving
    }

    /// The turn it's answering: which turn, the connection it answers through, how to give it more
    /// said through that connection, how to stop it, and its one task, which answers it and then
    /// leaves the agent idle.
    /// What's being put in words now, for the connection it came through.
    private var wording: Wording?

    /// How a message is arriving: collected until it's whole; heard as it comes, each thing heard
    /// opening the turn promised next; or answered already, in that turn, as it's given again.
    private enum Arriving: Sendable {
        case collected
        case heard(next: TurnID)
        case answered(in: TurnID)

        /// What its giver is told for a frame of it, before it's whole.
        var receipt: Receipt {
            switch self {
            case .collected: .arriving
            case .heard(let turn), .answered(let turn): .taken(in: turn)
            }
        }
    }

    /// The messages arriving through its connections, frame by frame.
    private var incoming = MessageAggregator<ClusterSystem.ActorID, Arriving>()

    /// Gives `chunks`, the sound of the message `id` as it arrives, to the agent's model that
    /// hears. Each thing it hears, once it's whole, is taken as what was said, after what the
    /// message's header says about it, as anything typed is: it opens a turn, or joins the one
    /// running. When the sound ends, or can't be heard, the caller is told the turn promised for
    /// what wasn't said won't come.
    private func hear<Output>(
        _ chunks: AsyncStream<Data>, of header: Header, as id: InputID, through connection: AgentConnection<Output>
    ) async
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        let type = header.mediaType
        do {
            let models = try await actorSystem.agentRuntime.models(for: state.agentID)
            guard let model = models.model(for: type.needs) else {
                throw AgentRuntimeError.configurationError("None of the agent's models can \(type.needs.rawValue).")
            }
            let taking = try await actorSystem.agentRuntime.listening(for: model.id.identifier, agentID: state.agentID)
            // Each thing said, once it's whole, is one input: received as anything typed is.
            for try await content in taking.listen(to: chunks, of: type) {
                guard case .heard(let promised)? = incoming[id] else { break }
                let said = AgentHistory.Input(
                    id: InputID(), content: Self.said(content, about: header.about), at: Date())
                var receipt = try await take(said, turn: promised, through: connection)
                if case .later = receipt {
                    // The turn settled meanwhile is over first: this opens the next.
                    _ = await current?.task.result
                    receipt = try await take(said, turn: promised, through: connection)
                }
                incoming[id] = .heard(next: TurnID())
                // It joined the turn running: the one promised for it doesn't open.
                if case .taken(let turn) = receipt, turn != promised {
                    try await connection.broadcast(AgentRunUpdate(turn: promised, event: .idle(at: Date())))
                }
            }
            if case .heard(let promised)? = incoming[id] {
                try await connection.broadcast(AgentRunUpdate(turn: promised, event: .idle(at: Date())))
            }
        } catch {
            let failure = Self.mapEndpointDependencyError(error)
            if case .heard(let promised)? = incoming[id] {
                try? await connection.broadcast([
                    AgentRunUpdate(turn: promised, event: .runFailed(error: failure, at: Date())),
                    AgentRunUpdate(turn: promised, event: .idle(at: Date())),
                ])
            }
        }
        incoming.done(id)
    }

    /// Whoever speaks through `connection` has said all they will: what's arriving as it comes
    /// through it has ended, and is heard out; a message that never became whole isn't said.
    distributed func saidAll<Output>(through connection: AgentConnection<Output>)
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        _ = incoming.close(connection.id)
    }

    private struct CurrentTurn {
        let turn: TurnID
        let connection: ClusterSystem.ActorID
        let said: @Sendable (AgentHistory.Input) async throws -> Joining
        let stop: @Sendable () async throws -> Void
        let task: Task<Void, any Error>
    }

    /// Opens a turn, when it's idle: asked while it's doing something, it says it's busy. The turn
    /// is in the history before it's answered, so what's said through its connection meanwhile
    /// joins it; a turn left open is one a crash interrupted. One task answers it, then compacts the
    /// history if the turn left it past the threshold, leaves the agent idle, and tells its caller
    /// so.
    private func begin<Output>(
        _ input: Content,
        opening: TurnOpening,
        turn id: TurnID,
        through connection: AgentConnection<Output>
    ) async throws -> CurrentTurn
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        // A caller that asked to hear the answer is given it aloud, as it's written.
        let caller = try await aloud(connection, in: id)
        // Checked and set with nothing awaited between: no second turn starts over this one.
        if case .busy(let busy) = currentStatus { throw AgentRuntimeError.busy(busy) }
        setStatus(.busy(.responding))
        let open: AgentHistory.OpenTurn
        switch opening {
        case .received(let said):
            do {
                try await emitReasoningEvent(.history(.received(said, turn: id)))
            } catch {
                setStatus(.idle)
                throw error
            }
            guard let opened = state.history.open else {
                setStatus(.idle)
                throw AgentRuntimeError.infrastructureFailure("The turn didn't open")
            }
            open = opened
        case .resumed(let turn):
            open = turn
        }
        let turn = AgentTurn<Output>(
            actorSystem: actorSystem,
            turn: open.id,
            caller: caller,
            said: Settling.said(in: state.history),
            record: { event async throws(AgentRuntimeError) in try await self.emitReasoningEvent(event) },
            answering: { relay, settle in
                let loop = await self.reasoningLoop(turnID: open.id, settle: settle)
                await self.recordActivity(.turn(.started, at: Date()))
                do {
                    try await loop.run(input, opening: .resumed(open), through: relay)
                    await self.recordActivity(.turn(.completed, at: Date()))
                } catch let loopError as ReasoningLoopError {
                    await self.recordActivity(.turn(.completed, at: Date()))
                    switch loopError {
                    case .failureNotEmitted(let runtimeError), .failed(let runtimeError):
                        throw runtimeError
                    }
                }
            }
        )
        // The turn's one task. It isn't cancelled: a turn is stopped by telling it so, and what
        // follows it, compaction and the next turn, goes on.
        let task = Task<Void, any Error> {
            let answered: Result<Void, any Error>
            do {
                try await turn.run()
                answered = .success(())
            } catch {
                answered = .failure(error)
            }
            await self.reasoningLoop().compactAfterTurn(compacting: { await self.setStatus(.busy(.compacting)) })
            if self.current?.turn == open.id { self.current = nil }
            self.setStatus(.idle)
            try await connection.broadcast(AgentRunUpdate(turn: open.id, event: .idle(at: Date())))
            try answered.get()
        }
        let opened = CurrentTurn(
            turn: open.id, connection: connection.id, said: { said in try await turn.said(said) },
            stop: { try await turn.stop() }, task: task)
        current = opened
        return opened
    }

    /// The connection a turn answers through, for a caller that asked for ``Spoken``: what the turn
    /// does goes on to `connection`, and its answer is said aloud as it's written, by the agent's
    /// model that talks, its audio going to `connection` too, in frames. The answer is given whole
    /// only once it's all said. Any other caller's connection is as it was.
    private func aloud<Output>(_ connection: AgentConnection<Output>, in turn: TurnID) async throws(AgentRuntimeError)
        -> AgentConnection<Output>
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        guard Output.self == Spoken.self else { return connection }
        let models = try await actorSystem.agentRuntime.models(for: state.agentID)
        guard let talks = models.model(for: .talk) else {
            throw .configurationError("None of the agent's models can talk.")
        }
        let talking: RunnerTalking
        do {
            talking = try await actorSystem.agentRuntime.talking(for: talks.id.identifier, agentID: state.agentID)
        } catch {
            throw Self.mapEndpointDependencyError(error)
        }
        let speaking = Speaking(talking: talking, logger: actorSystem.log) { frame in
            // The answer's text is its first part; its audio, the next.
            try await connection.broadcast(
                AgentRunUpdate(turn: turn, event: .modelOutputAdded(frame, index: 1, at: Date())))
        }
        return AgentConnection<Output>(actorSystem: actorSystem) { update in
            switch update.event {
            case .modelOutputPartialUpdated(let text, _):
                if let text = text as? String { await speaking.wrote(text) }
            case .responseRecorded(let answer, _):
                if let answer = answer as? Spoken { await speaking.wrote(answer.text) }
                await speaking.finish()
            case .runFailed:
                await speaking.stop()
            default:
                break
            }
            try await connection.broadcast(update)
        }
    }

    /// Whether a turn is open on this actor: the live signal the `AgentObserver` uses.
    public distributed var isWorking: Bool {
        currentStatus != .idle || state.history.open != nil
    }

    /// What it's doing now: idle, answering, or compacting its history.
    public distributed var status: AgentStatus { currentStatus }

    private func setStatus(_ status: AgentStatus) {
        guard currentStatus != status else { return }
        currentStatus = status
        recordActivity(.status(status, at: Date()))
    }

    // MARK: Activity

    /// `activity` told to whoever reads it now. One that can't be told is told to no one: what the
    /// agent does goes on.
    private func recordActivity(_ activity: AgentActivity) {
        do {
            try continuation.yield(activity)
        } catch {
            actorSystem.log.warning(
                "An agent's activity wasn't told",
                metadata: ["agentID": .string(state.agentID.rawValue), "error": .string(String(describing: error))])
        }
    }

    /// Applies a journaled event. Events are checked against the state before they're journaled
    /// (`emitReasoningEvent(_:)`), so one the state can't take means the journal isn't this
    /// agent's: replay stops there, loudly.
    public func handleEvent(_ event: AgentEvent) {
        do {
            try state.apply(event)
        } catch {
            preconditionFailure("Journal of \(state.agentID.rawValue) has an event its history can't take: \(error)")
        }
    }

    /// Adapts the event-sourcing API to the typed event port consumed by
    /// ``ReasoningLoop``. Infrastructure errors are translated once here;
    /// the loop cannot accidentally leak a raw storage failure.
    private func emitReasoningEvent(_ event: AgentEvent) async throws(AgentRuntimeError) {
        do {
            _ = try state.applying(event)
        } catch {
            throw AgentRuntimeError.invalidHistory(error)
        }
        do {
            try await emit(event: event)
        } catch {
            if error is CancellationError {
                throw AgentRuntimeError.cancelled
            }
            if let runtimeError = error as? AgentRuntimeError {
                throw runtimeError
            }
            throw AgentRuntimeError.persistenceFailure(
                "Could not record agent event: \(error)"
            )
        }
    }

    // MARK: - Reasoning loop host

    /// The reasoning loop this actor hosts. Built per access from stable,
    /// activation-scoped dependencies; the closures hop back onto this actor,
    /// so turns keep journaling and activity streaming through this instance.
    ///
    /// The turn runs under the node's authority, which decides for whoever the turn is for, and
    /// flows into its tool registry and its endpoint. Endpoint creation is scoped to the turn, so no provider resource can carry
    /// authority or configuration across turns.
    private func reasoningLoop(
        turnID: TurnID = TurnID(), settle: @escaping @Sendable (_ heard: Int) async -> Settling = { _ in .answer }
    ) async -> ReasoningLoop<ContinuousClock> {
        let turnAuthority = actorSystem.agentRuntime.authority(actorSystem)
        return ReasoningLoop<ContinuousClock>(
            agentID: state.agentID,
            turnID: turnID,
            logger: actorSystem.log,
            authority: turnAuthority,
            context: { () async throws(AgentRuntimeError) -> TurnContext in
                try await self.buildTurnContext()
            },
            rebuildContext: { (snapshot: TurnContext) async throws(AgentRuntimeError) -> TurnContext in
                try await self.buildTurnContext(reusing: snapshot)
            },
            endpoint: { turnContext async throws(AgentRuntimeError) -> any ModelEndpoint in
                // What answers is the agent's model for text: the first of its models that can.
                guard let answering = turnContext.promptContext.models.model(for: .text) else {
                    throw AgentRuntimeError.configurationError("None of the agent's models can text.")
                }
                do {
                    return try await self.actorSystem.agentRuntime.endpoint(
                        for: answering.id.identifier,
                        agentID: self.state.agentID,
                        workspace: self.workspace,
                        executionPolicy: turnContext.promptContext.definition.behavior.execution,
                        authority: turnAuthority,
                        reasoningEffort: answering.reasoningEffort,
                        contextWindow: answering.contextWindow
                    )
                } catch {
                    throw Self.mapEndpointDependencyError(error)
                }
            },
            modelReasoningPolicy: actorSystem.agentRuntime.modelReasoningPolicy,
            session: { (turnContext: AgentTurnContext) async throws(AgentRuntimeError) -> AgentSession in
                try await self.takeSession(authority: turnAuthority, turnContext: turnContext)
            },
            keepSession: { await self.keep($0) },
            emit: { (event: AgentEvent) async throws(AgentRuntimeError) in
                try await self.emitReasoningEvent(event)
            },
            recordActivity: { await self.recordActivity($0) },
            compactor: actorSystem.agentRuntime.contextCompactor,
            compactionOperation: actorSystem.agentRuntime.compactionOperation,
            assemblePrompt: actorSystem.agentRuntime.assemblePrompt,
            clock: ContinuousClock(),
            maxToolRounds: actorSystem.agentRuntime.maxToolRounds,
            settle: settle
        )
    }

    private func buildTurnContext(
        reusing snapshot: TurnContext? = nil
    ) async throws(AgentRuntimeError) -> TurnContext {
        let runtime = actorSystem.agentRuntime
        let assemblePrompt = runtime.assemblePrompt
        let agentID: AgentID
        let definition: AgentDefinition
        let contextManifest: ContextManifest
        let instructions: PromptAssemblyInstructions
        let models: NonEmpty<[Model]>

        if let snapshot {
            // A turn owns these inputs for its entire lifetime. Only the
            // journal-derived history and summary below are refreshed.
            agentID = snapshot.promptContext.agentID
            definition = snapshot.promptContext.definition
            contextManifest = snapshot.promptContext.contextManifest
            instructions = snapshot.promptContext.instructions
            models = snapshot.promptContext.models
        } else {
            do {
                contextManifest =
                    try await runtime.contextProvider?.manifest(state.agentID, actorSystem)
                    ?? ContextManifest(items: [])
            } catch {
                throw mapInfrastructureDependencyError(
                    error,
                    operation: "Could not build model context"
                )
            }
            agentID = state.agentID
            // Resolve host-owned agent configuration at the turn boundary.
            // The resulting definition is retained in this TurnContext so
            // edits made while the turn is running cannot mix configuration
            // across model rounds, tool calls, or compaction.
            do {
                definition = try await runtime.definition(for: self.spawnConfig)
            } catch {
                throw mapInfrastructureDependencyError(
                    error,
                    operation: "Could not resolve agent configuration"
                )
            }
            instructions = runtime.promptInstructions
            models = try await runtime.models(for: state.agentID)
        }

        let promptContext = PromptContext(
            agentID: agentID,
            definition: definition,
            models: models,
            history: state.history,
            contextManifest: contextManifest,
            instructions: instructions
        )
        return TurnContext(
            preparedRequest: assemblePrompt(promptContext),
            promptContext: promptContext,
            latestContextUsage: state.latestContextUsage
        )
    }

    /// The tool registry for one turn, built fresh on every turn: host tools
    /// derive from the current turn context, and a
    /// cache of journaled state is a staleness bug in a distributed world —
    /// a tool registered while this agent was idle must appear on its very
    /// next turn. Rebuilding is cheap: value-type tool construction plus the
    /// providers' journal replays, against turns that are seconds apart.
    /// A turn builds under the node's `authority`.
    private func takeSession(
        authority: any Authority,
        turnContext: AgentTurnContext
    ) async throws(AgentRuntimeError) -> AgentSession {
        // The turn holds the agent's session while it runs, under this turn's authority and tools.
        let kept = self.session.take()
        let started = kept == nil
        var session = kept ?? AgentSession()
        session.authority = authority
        try await registerTools(in: &session, turnContext: turnContext)
        // Started again: it's back on the pages it was on, as they are now.
        if started { await session.restore(state.history.openPages) }
        return session
    }

    /// Takes the agent's session back from a turn that ended.
    private func keep(_ session: consuming AgentSession) {
        self.session = consume session
    }

    /// Registers the host's turn tools into the turn's `scope`. Runs once per turn
    /// (see ``takeSession(authority:turnContext:)``).
    private func registerTools(
        in session: inout AgentSession,
        turnContext: AgentTurnContext
    ) async throws(AgentRuntimeError) {
        let runtime = actorSystem.agentRuntime
        let turnTools: TurnTools
        do {
            turnTools = try await runtime.turnTools(
                for: turnContext,
                actorSystem: actorSystem
            )
        } catch {
            throw mapInfrastructureDependencyError(error, operation: "Could not load agent tools")
        }
        session.offer(turnTools)
    }

    private static func mapEndpointDependencyError(_ error: any Error) -> AgentRuntimeError {
        if error is CancellationError { return .cancelled }
        if let runtimeError = error as? AgentRuntimeError { return runtimeError }
        return .configurationError("Could not resolve model endpoint: \(error)")
    }

    private func mapInfrastructureDependencyError(
        _ error: any Error,
        operation: String
    ) -> AgentRuntimeError {
        if error is CancellationError { return .cancelled }
        if let runtimeError = error as? AgentRuntimeError { return runtimeError }
        return .infrastructureFailure("\(operation): \(error)")
    }

}

extension ClusterSystem {
    /// The agent with this identity, activating it if it is idle.
    ///
    /// An agent is who its id says: asked for by its agent id, it's that agent, with that agent's
    /// history, and nothing else is passed to say so. Its id among the host's actors is as the host
    /// names its agents (``AgentNaming``). Its configuration is the host's policy over
    /// its id (see ``AgentRuntimePlugin/SpawnConfigProvider``).
    public func agent(_ agentID: AgentID) async throws -> Agent {
        try await virtualActors.getActor(identifiedBy: agentRuntime.naming.id(agentID))
    }
}

extension Agent {
    /// Receptionist key for dynamically spawned agents. Registration is by
    /// actor ID only, so it does not keep the actor alive.
    public static var agentKey: DistributedReception.Key<Agent> {
        "agent-key"
    }
}

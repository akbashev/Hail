public import AnyLanguageModel
public import Distributed
public import DistributedCluster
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
public distributed actor Agent: AsyncSequence {
    public typealias Event = AgentEvent
    public typealias ActorSystem = ClusterSystem
    public typealias Element = AgentActivity
    public typealias State = AgentState
    /// An agent is activated by identity alone. Its configuration is a host
    /// policy derived from that identity (see
    /// ``AgentRuntimePlugin/SpawnConfigProvider``), so every caller that
    /// addresses the agent activates the same agent, whoever gets there first.
    public typealias Dependency = AgentID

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

    // Ephemeral activity stream (status/thinking/text/tool), shaped like
    // `DistributedSequence`: each subscriber (iterator) carries a stable UUID; the
    // actor parks one continuation per subscriber and fans each fragment out to all
    // of them. Not journaled. A fragment recorded while a subscriber's pull is
    // parked resumes it directly; a fragment recorded between pulls is buffered
    // per subscriber (bounded) and drained on the next pull, so the turn's
    // closing bracket — recorded microseconds after the last progress fragment,
    // long before the subscriber can re-park over a distributed round-trip — is
    // never lost.
    private var activityWaiters: [UUID: CheckedContinuation<AgentActivity?, Never>] = [:]
    private var activityBuffers: [UUID: [AgentActivity]] = [:]

    /// Cap on one subscriber's backlog. Only a subscriber that vanished without
    /// cancelling ever accumulates; the cap bounds that leak. Overflow evicts
    /// the oldest progress fragment first — statuses are transient narration,
    /// superseded by the next one — so turn brackets and display messages
    /// survive even then.
    private static let activityBufferLimit = 128

    public init(actorSystem: ClusterSystem, dependency agentID: AgentID) async throws {
        self.actorSystem = actorSystem
        self._agentID = agentID
        self.state = AgentState(agentID: agentID)
        let spawnConfig = try await actorSystem.agentRuntime.spawnConfig(for: agentID)
        self.snapshotting = await actorSystem.agentRuntime.snapshotting(for: spawnConfig)
        let workspace = try await actorSystem.agentRuntime.workspace(for: spawnConfig)
        // Configuration is supplied by the embedding host. Hail neither knows
        // nor assumes where definitions are persisted.
        let definition = try await actorSystem.agentRuntime.definition(for: spawnConfig, on: actorSystem)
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
                let stream = AgentStream<String>(actorSystem: actorSystem)
                Task {
                    defer { stream.finish() }
                    do {
                        try await self.begin(
                            turn.input.content, opening: .resumed(turn), turn: turn.id, through: stream.connection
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
        let waiters = activityWaiters
        activityWaiters.removeAll()
        activityBuffers.removeAll()
        for waiter in waiters.values {
            waiter.resume(returning: nil)
        }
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
    distributed func receive<Input: ConvertibleToGeneratedContent & Codable & Sendable, Output>(
        _ input: Input,
        id: InputID,
        through connection: AgentConnection<Output>
    ) async throws -> Receipt
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        switch state.history.place(of: id) {
        case .open?:
            // Its turn is running, for whoever opened it: asked again once it's over, it has its reply.
            throw AgentRuntimeError.busy(.responding)
        case .closed(let closed)?:
            if case .replied(let reply) = closed.outcome {
                let content = try Output(reply.content)
                // With everything the turn was given, so its caller knows what the reply answers.
                let given =
                    [closed.input] + closed.steps.compactMap { if case .said(let more) = $0 { more } else { nil } }
                try await connection.broadcast(
                    given.map { AgentRunUpdate(turn: closed.id, event: .received($0, at: $0.at)) } + [
                        AgentRunUpdate(turn: closed.id, event: .responseRecorded(content: content, at: reply.at)),
                        AgentRunUpdate(turn: closed.id, event: .runCompleted(at: reply.at)),
                        AgentRunUpdate(turn: closed.id, event: .idle(at: Date())),
                    ])
                return .taken(in: closed.id)
            }
        case nil:
            break
        }
        let said = AgentHistory.Input(id: id, content: input.generatedContent, at: Date())
        if let turn = current, turn.connection == connection.id {
            switch try await turn.said(said) {
            case .joined: return .taken(in: turn.turn)
            case .settled: return .later(after: turn.turn)
            }
        }
        return .taken(in: try await begin(input, opening: .received(said), turn: TurnID(), through: connection).turn)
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
    }

    /// The turn it's answering: which turn, the connection it answers through, how to give it more
    /// said through that connection, how to stop it, and its one task, which answers it and then
    /// leaves the agent idle.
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
    private func begin<Input: Codable & Sendable, Output>(
        _ input: Input,
        opening: TurnOpening,
        turn id: TurnID,
        through connection: AgentConnection<Output>
    ) async throws -> CurrentTurn
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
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
            caller: connection,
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

    /// Its reply to `input`, as one call, like Foundation Models' `respond(to:)`: the turn runs
    /// here, on its node, and only the reply goes back to whoever asked. A caller that stops waiting
    /// stops the turn. Callers that want what the turn does on the way use
    /// ``streamResponse(to:generating:)``.
    ///
    /// Asked again with the same `id`, it isn't answered twice: the reply it gave is given again.
    public distributed func respond<Input: ConvertibleToGeneratedContent & Codable & Sendable, Output>(
        to input: Input,
        id: InputID = InputID()
    ) async throws -> Output
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        let replies = TurnReplies<Output>()
        let connection = AgentConnection<Output>(actorSystem: actorSystem) { update in replies.saw(update) }
        guard case .taken(let turn) = try await receive(input, id: id, through: connection) else {
            throw AgentRuntimeError.busy(.responding)
        }
        return try await withTaskCancellationHandler {
            try await replies.reply(of: turn)
        } onCancel: {
            _ = Task { try await self.stop(turn) }
        }
    }

    @available(*, deprecated, renamed: "respond(to:)")
    public distributed func respond<Input: ConvertibleToGeneratedContent & Codable & Sendable, Output>(
        _ input: Input
    ) async throws -> Output
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
        try await respond(to: input)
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

    // MARK: Activity stream

    /// Resumes the subscriber with the next activity fragment: a buffered one
    /// if fragments were recorded while it was between pulls, otherwise parks
    /// until the next fragment is published. Mirrors
    /// `DistributedSequence.getNext(_:)`; the subscriber identity is the
    /// iterator's stable UUID. The first pull registers the subscriber — only
    /// registered subscribers accumulate a backlog.
    public distributed func getNext(_ subscriber: UUID) async -> AgentActivity? {
        if var buffer = activityBuffers[subscriber], !buffer.isEmpty {
            let next = buffer.removeFirst()
            activityBuffers[subscriber] = buffer
            return next
        }
        if activityBuffers[subscriber] == nil {
            activityBuffers[subscriber] = []
        }
        return await withCheckedContinuation { self.activityWaiters[subscriber] = $0 }
    }

    /// Tears down the subscriber, resuming any parked pull with `nil` and
    /// dropping its backlog. Idempotent.
    public distributed func cancel(_ subscriber: UUID) {
        activityBuffers.removeValue(forKey: subscriber)
        guard let waiter = activityWaiters.removeValue(forKey: subscriber) else { return }
        waiter.resume(returning: nil)
    }

    // MARK: - AsyncSequence

    /// Activity streaming shaped like `DistributedSequence`: consumers
    /// `for await activity in agent`, each iteration pulling one fragment.
    public nonisolated func makeAsyncIterator() -> ActivityIterator {
        ActivityIterator(ref: self)
    }

    public final class ActivityIterator: AsyncIteratorProtocol {
        /// Weak by design: the subscription must not keep the agent alive at
        /// rest. A parked pull pins only for the duration of the in-flight
        /// call; a deactivated agent ends the stream with `nil`, the same
        /// shape as the `shouldDeactivate()` flush.
        private weak var ref: Agent?
        private let uuid: UUID = UUID()

        init(ref: Agent) {
            self.ref = ref
        }

        /// Cancellation-aware pull: a consumer whose task is cancelled (chat
        /// closed, shutdown) unplugs itself immediately instead of staying
        /// parked in `activityWaiters` and pinning the agent.
        public func next() async -> AgentActivity? {
            if Task.isCancelled { return nil }
            guard let ref else { return nil }
            return await withTaskCancellationHandler { [ref, uuid] in
                try? await ref.getNext(uuid)
            } onCancel: { [ref, uuid] in
                Task.detached { try? await ref.cancel(uuid) }
            }
        }

        deinit {
            let ref = ref
            let uuid = uuid
            Task.detached { try? await ref?.cancel(uuid) }
        }
    }

    private func recordActivity(_ activity: AgentActivity) {
        // Fan the fragment out to every parked subscriber; a registered
        // subscriber between pulls (not parked) picks it up from its backlog
        // on the next pull instead. Without the backlog the turn's closing
        // bracket — recorded immediately after the last progress fragment —
        // would outrun the subscriber's re-park round-trip and consumers
        // would never learn the turn ended.
        let waiters = activityWaiters
        activityWaiters.removeAll()
        for waiter in waiters.values {
            waiter.resume(returning: activity)
        }
        let unparked = activityBuffers.keys.filter { waiters[$0] == nil }
        for subscriber in unparked {
            append(activity, toBacklogOf: subscriber)
        }
    }

    private func append(_ activity: AgentActivity, toBacklogOf subscriber: UUID) {
        activityBuffers[subscriber, default: []].append(activity)
        guard var buffer = activityBuffers[subscriber], buffer.count > Self.activityBufferLimit else { return }
        if let progressIndex = buffer.firstIndex(where: {
            if case .turn(.progress, _) = $0 { return true }
            return false
        }) {
            buffer.remove(at: progressIndex)
        } else {
            buffer.removeFirst()
        }
        activityBuffers[subscriber] = buffer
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
                let modelConfiguration = turnContext.promptContext.modelConfiguration
                do {
                    return try await self.actorSystem.agentRuntime.endpoint(
                        for: modelConfiguration.model.identifier,
                        agentID: self.state.agentID,
                        workspace: self.workspace,
                        executionPolicy: turnContext.promptContext.definition.behavior.execution,
                        authority: turnAuthority,
                        reasoningEffort: modelConfiguration.reasoningEffort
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
        let modelConfiguration: ModelConfiguration

        if let snapshot {
            // A turn owns these inputs for its entire lifetime. Only the
            // journal-derived history and summary below are refreshed.
            agentID = snapshot.promptContext.agentID
            definition = snapshot.promptContext.definition
            contextManifest = snapshot.promptContext.contextManifest
            instructions = snapshot.promptContext.instructions
            modelConfiguration = snapshot.promptContext.modelConfiguration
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
                definition = try await runtime.definition(for: self.spawnConfig, on: actorSystem)
            } catch {
                throw mapInfrastructureDependencyError(
                    error,
                    operation: "Could not resolve agent configuration"
                )
            }
            instructions = runtime.promptInstructions
            modelConfiguration = try await runtime.modelConfiguration(for: state.agentID, on: actorSystem)
        }

        let promptContext = PromptContext(
            agentID: agentID,
            definition: definition,
            modelConfiguration: modelConfiguration,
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
    /// Prefer this over `virtualActors.getActor`: that API is generic over
    /// the dependency, so passing anything but an `AgentID` compiles and
    /// fails only at activation. Here the identity is the only input, as it
    /// must be — an agent's configuration is the host's policy over its id
    /// (see ``AgentRuntimePlugin/SpawnConfigProvider``).
    public func agent(_ agentID: AgentID) async throws -> Agent {
        try await virtualActors.getActor(
            identifiedBy: VirtualActorID(rawValue: agentID.rawValue),
            dependency: agentID
        )
    }
}

extension Agent {
    /// Receptionist key for dynamically spawned agents. Registration is by
    /// actor ID only, so it does not keep the actor alive.
    public static var agentKey: DistributedReception.Key<Agent> {
        "agent-key"
    }
}

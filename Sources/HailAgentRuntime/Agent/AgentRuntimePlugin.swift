public import AnySpeechModel
public import DistributedCluster
public import EventSourcing
import Foundation
public import HailCore
public import HailModelRuntime
public import ScopedEffect

// MARK: - Directory entry

public struct AgentDirectoryEntry: Codable, Sendable {
    public let agentID: AgentID
    public let role: Role
    public let definition: AgentDefinition?
    /// Spawn config the agent was activated with, so any caller can resolve and
    /// reach it by `AgentID` (e.g. to subscribe to its activity stream).
    public let spawnConfig: AgentSpawnConfig?

    public init(
        agentID: AgentID,
        definition: AgentDefinition? = nil,
        spawnConfig: AgentSpawnConfig? = nil
    ) {
        self.agentID = agentID
        self.role = agentID.role
        self.definition = definition
        self.spawnConfig = spawnConfig
    }
}

public enum AgentDirectoryError: Error, Sendable, Equatable {
    case unavailable
}

public enum AgentRuntimeConfigurationError: Error, Sendable, Equatable {
    case invalidMaxToolRounds(Int)
}

// MARK: - Active-agent index

/// A cluster singleton that holds the in-memory active-agent directory.
///
/// This is deliberately a liveness index, not a durable existence catalog:
/// passivation removes an entry, and a process/node restart may temporarily
/// lose entries until actors activate and register again. Durable agent state
/// remains in each agent's event journal. It is used for active-agent
/// discovery and observability only; actor routing and lifecycle do not depend
/// on it.
public distributed actor ActiveAgentIndex: ClusterSingleton {
    private var entries: [AgentID: AgentDirectoryEntry] = [:]

    public distributed func register(entry: AgentDirectoryEntry) {
        self.entries[entry.agentID] = entry
    }

    public distributed func unregister(agentID: AgentID) {
        self.entries.removeValue(forKey: agentID)
    }

    public distributed func entry(forAgentID agentID: AgentID) -> AgentDirectoryEntry? {
        self.entries[agentID]
    }

    public distributed func agents(ofType role: Role) -> [AgentDirectoryEntry] {
        self.entries.values.filter { $0.role == role }
    }

    public distributed func allAgents() -> [AgentDirectoryEntry] {
        Array(self.entries.values)
    }
}

// MARK: - Runtime plugin

/// The single cluster plugin that hosts the active-agent index, resolves model
/// endpoints, and delegates tool injection and prompt strategy to configurable
/// closures.
///
/// A host configures these closures at bootstrap, keeping product-specific
/// persistence, tools, and policy outside Hail.
public actor AgentRuntimePlugin: ActorLifecyclePlugin {
    /// Selects the event-sourcing snapshot policy for one agent activation.
    /// Keeping this in the runtime plugin lets hosts choose cadence and
    /// retention without putting executable closures into `AgentSpawnConfig`.
    public typealias SnapshottingProvider =
        @Sendable (_ spawnConfig: AgentSpawnConfig) -> Snapshotting<AgentEvent, AgentState>

    public typealias TurnToolsProvider =
        @Sendable (
            _ context: AgentTurnContext,
            _ actorSystem: ClusterSystem
        ) async throws -> TurnTools

    /// Derives an agent's configuration from its identity. An agent is
    /// activated by `AgentID` alone — by its owner, another agent messaging
    /// it, or a dashboard reading it — so its configuration must be a host
    /// policy over that identity, never data an activating caller supplies:
    /// otherwise whichever caller happens to activate it first decides how it
    /// is built.
    public typealias SpawnConfigProvider =
        @Sendable (_ agentID: AgentID) async throws(AgentRuntimeError) -> AgentSpawnConfig

    /// Resolves the host's physical workspace for an agent's logical scope.
    /// The result is activation-time state and is never persisted with the
    /// distributed spawn config.
    public typealias WorkspaceProvider =
        @Sendable (_ spawnConfig: AgentSpawnConfig) async throws(AgentRuntimeError) -> AgentWorkspace

    /// Loads a definition from the host's chosen configuration store, on the
    /// node the agent runs on. Returning `nil` selects Hail's generic role
    /// default.
    public typealias DefinitionProvider =
        @Sendable (_ spawnConfig: AgentSpawnConfig, _ actorSystem: ClusterSystem) async throws -> AgentDefinition?

    /// Host hook for selecting the complete model configuration used by the
    /// next turn, on the node the agent runs on. A missing or unavailable
    /// configuration is an error, not a reason to reuse an older model.
    public typealias ModelSelectionProvider =
        @Sendable (_ request: ModelSelectionRequest, _ actorSystem: ClusterSystem) async throws -> NonEmpty<[Model]>

    /// Host-owned extension point for model providers not built into Hail, on
    /// the node the agent runs on. Returning `nil` delegates to Hail's built-in
    /// provider routing.
    public typealias ModelEndpointProvider =
        @Sendable (_ request: ModelEndpointRequest, _ actorSystem: ClusterSystem) async throws -> (any ModelEndpoint)?

    /// A host's own model that hears or talks, for an agent's model Hail doesn't make itself, on
    /// the node the model runs on: one of any-speech-model's, as a host's language models are
    /// AnyLanguageModel's. What it can do, it says itself. Returning `nil` leaves it to Hail's
    /// providers.
    public typealias SpeechModelProvider =
        @Sendable (_ model: AgentModel, _ agentID: AgentID, _ actorSystem: ClusterSystem) async throws -> (any SpeechModel)?

    public static let pluginKey: Key = "$agentRuntime"

    public nonisolated var key: Key {
        Self.pluginKey
    }

    /// Running once its node starts it, with what it has only while it runs: the node, which it's
    /// reached through (`system.agentRuntime`), so the node of everything it's asked; the node's
    /// model router; and the cluster's index of active agents. Stopped before that, and once its
    /// node stops it, when it lets all of them go.
    private var state = State.stopped
    private enum State {
        case stopped
        case running(ClusterSystem, router: ModelRouter, activeAgents: ActiveAgentIndex)
    }
    private let deliveryTracker: AgentDeliveryTracker
    private let routerConfiguration: ModelRouterConfiguration
    private let modelEndpointProvider: ModelEndpointProvider?
    /// Host-selected ceiling on tool-call rounds within a single turn.
    /// There is intentionally no runtime fallback: this is an application
    /// safety policy supplied at composition time.
    public let maxToolRounds: Int

    /// Host policy for per-request reasoning overrides. It receives only
    /// structured turn state; prompt-language classification belongs to the
    /// host, if a host chooses to add it at all.
    public let modelReasoningPolicy: ModelReasoningPolicy

    /// Optional closure that returns the host's tools for one turn.
    /// Invoked once per turn after the input has been normalized to a
    /// ``AgentTurnContext``. Tool construction should be cheap and
    /// side-effect-free: value construction is fine, network calls are not.
    public var turnToolsProvider: TurnToolsProvider?

    /// What decides every effect an agent's turn makes on a node: one authority for the node,
    /// made for the node it runs on, never one per agent. An agent acts for whoever its turn is
    /// for, so the authority decides for them, as the host knows who that is.
    public let authority: @Sendable (ClusterSystem) -> any Authority

    /// A host's own models that hear or talk.
    public let speechModelProvider: SpeechModelProvider?

    public let workspaceProvider: WorkspaceProvider

    public let spawnConfigProvider: SpawnConfigProvider

    /// How the host names its agents among its actors.
    public nonisolated let naming: AgentNaming

    public var definitionProvider: DefinitionProvider?

    /// Host-owned model selection for each turn. A new configuration is
    /// resolved before every turn, so application model changes take effect
    /// without replacing the durable agent.
    public let modelSelectionProvider: ModelSelectionProvider

    /// Pure transformation that assembles an agent's model request.
    public let assemblePrompt: PromptAssembler

    /// Product/host instructions rendered by the standard assembler. The
    /// runtime supplies structure and context; the host owns its task rules.
    public let promptInstructions: PromptAssemblyInstructions

    /// Optional compactor: consulted before requests, its result is journaled
    /// as one `compacted` conversation event.
    public let contextCompactor: (any ContextCompactor)?

    /// Optional host-defined typed report generation for compaction.
    public let compactionOperation: CompactionOperation?

    /// Host-selected executable snapshot policy. The default interprets the
    /// serializable policy in ``AgentSpawnConfig``; hosts may inject a custom
    /// provider for rules that cannot be represented by that value.
    public let snapshottingProvider: SnapshottingProvider

    /// Provider that resolves external context documents for an agent turn.
    /// When nil, the runtime falls back to inline context.
    public let contextProvider: AgentContextProvider?

    public init(
        maxToolRounds: Int,
        routerConfiguration: ModelRouterConfiguration,
        modelEndpointProvider: ModelEndpointProvider? = nil,
        speechModelProvider: SpeechModelProvider? = nil,
        turnToolsProvider: TurnToolsProvider? = nil,
        authority: @escaping @Sendable (ClusterSystem) -> any Authority,
        workspaceProvider: @escaping WorkspaceProvider,
        spawnConfigProvider: @escaping SpawnConfigProvider = { AgentSpawnConfig(agentID: $0) },
        naming: AgentNaming = .byItsAgentID,
        definitionProvider: DefinitionProvider? = nil,
        modelSelectionProvider: @escaping ModelSelectionProvider,
        contextProvider: AgentContextProvider? = nil,
        contextCompactor: (any ContextCompactor)? = nil,
        compactionOperation: CompactionOperation? = nil,
        snapshottingProvider: @escaping SnapshottingProvider = { spawnConfig in
            AgentRuntimePlugin.defaultSnapshotting(for: spawnConfig.snapshotPolicy)
        },
        promptInstructions: PromptAssemblyInstructions = PromptAssemblyInstructions(),
        assemblePrompt: @escaping PromptAssembler = assembleStandardPrompt,
        modelReasoningPolicy: @escaping ModelReasoningPolicy = { _ in .providerDefault }
    ) throws(AgentRuntimeConfigurationError) {
        guard maxToolRounds > 0 else {
            throw .invalidMaxToolRounds(maxToolRounds)
        }
        self.routerConfiguration = routerConfiguration
        self.modelEndpointProvider = modelEndpointProvider
        self.speechModelProvider = speechModelProvider
        self.deliveryTracker = AgentDeliveryTracker()
        self.maxToolRounds = maxToolRounds
        self.modelReasoningPolicy = modelReasoningPolicy
        self.turnToolsProvider = turnToolsProvider
        self.authority = authority
        self.workspaceProvider = workspaceProvider
        self.spawnConfigProvider = spawnConfigProvider
        self.naming = naming
        self.definitionProvider = definitionProvider
        self.modelSelectionProvider = modelSelectionProvider
        self.contextProvider = contextProvider
        self.contextCompactor = contextCompactor
        self.compactionOperation = compactionOperation
        self.snapshottingProvider = snapshottingProvider
        self.promptInstructions = promptInstructions
        self.assemblePrompt = assemblePrompt
    }

    public func snapshotting(
        for spawnConfig: AgentSpawnConfig
    ) -> Snapshotting<AgentEvent, AgentState> {
        snapshottingProvider(spawnConfig)
    }

    /// Translates the Codable spawn intent into the executable event-sourcing
    /// policy. This is the only place where Hail's compaction event is coupled
    /// to the generic snapshotting predicate.
    public static func defaultSnapshotting(
        for policy: AgentSnapshotPolicy
    ) -> Snapshotting<AgentEvent, AgentState> {
        switch policy {
        case .disabled:
            return .disabled

        case .periodic(let every, let retention):
            return .every(
                numberOfEvents: max(1, every),
                retention: retentionCriteria(for: retention)
            )

        case .periodicOrWhenCompacted(let every, let retention):
            return .every(
                numberOfEvents: max(1, every),
                retention: retentionCriteria(for: retention),
                orWhen: snapshotOnCompaction
            )

        case .whenCompacted:
            return .when(snapshotOnCompaction)
        }
    }

    private static let snapshotOnCompaction: @Sendable (AgentEvent, AgentState, Int64) -> Bool = { event, _, _ in
        if case .history(.compacted) = event { return true }
        return false
    }

    private static func retentionCriteria(
        for retention: AgentSnapshotRetention
    ) -> RetentionCriteria {
        switch retention {
        case .keepAll:
            return .keepAll
        case .keepLast(let count):
            return .keepLast(max(1, count))
        }
    }

    /// The host's configuration for one agent identity.
    public func spawnConfig(for agentID: AgentID) async throws(AgentRuntimeError) -> AgentSpawnConfig {
        let config = try await spawnConfigProvider(agentID)
        guard config.agentID == agentID else {
            throw .configurationError(
                "Spawn config provider returned '\(config.agentID)' for '\(agentID)'"
            )
        }
        return config
    }

    /// Resolves the host workspace for one activation.
    public func workspace(for spawnConfig: AgentSpawnConfig) async throws(AgentRuntimeError) -> AgentWorkspace {
        let workspace = try await workspaceProvider(spawnConfig)
        guard !workspace.rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .configurationError("Workspace provider returned an empty root")
        }
        return workspace
    }

    /// The definition of the agent `spawnConfig` spawns, as the host gives it to an agent on this
    /// node.
    public func definition(for spawnConfig: AgentSpawnConfig) async throws -> AgentDefinition {
        try await definitionProvider?(spawnConfig, try running().system)
            ?? .defaultDefinition(for: spawnConfig.agentID.role)
    }

    /// The models the agent `agentID` uses, in the order they're preferred, as the host selects
    /// them for an agent on this node.
    public func models(
        for agentID: AgentID
    ) async throws(AgentRuntimeError) -> NonEmpty<[Model]> {
        do {
            return try await modelSelectionProvider(ModelSelectionRequest(agentID: agentID), try running().system)
        } catch {
            throw .configurationError(
                "Could not resolve the agent's models: \(error)"
            )
        }
    }

    // MARK: Model endpoints

    /// Creates the endpoint for one execution turn. The endpoint is not
    /// retained by the runtime.
    ///
    /// The model runs on the agent's runner, on a node its provider can run on: Apple's on a node
    /// with Foundation Models, a llama.cpp model on one with local models, any other on any node.
    /// The endpoint given here sends each request there, and brings back what the model does, its
    /// tool calls too, for the turn to run. The runner makes the model with its node's own
    /// configuration, so `workspace` and `authority`, which are this node's, stay here.
    public func endpoint(
        for model: String,
        agentID: AgentID,
        workspace: AgentWorkspace? = nil,
        executionPolicy: AgentExecutionPolicy = .autonomousWorkspace,
        authority: (any Authority)? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        contextWindow: Int? = nil
    ) async throws(ModelRouterError) -> any ModelEndpoint {
        let parsed: AgentModel
        do {
            parsed = try AgentModel(model)
        } catch {
            throw .invalidModel(error)
        }
        do {
            return try await RunnerEndpoint.make(
                for: ModelRunnerTarget(
                    model: model, agentID: agentID, executionPolicy: executionPolicy, reasoningEffort: reasoningEffort,
                    contextWindow: contextWindow),
                provider: parsed.provider,
                on: try running().system
            )
        } catch {
            throw .endpointProviderFailed(parsed.provider, String(describing: error))
        }
    }

    /// The endpoint this node makes for a model, with its own configuration: what a runner on this
    /// node runs.
    package func localEndpoint(
        for model: String,
        agentID: AgentID,
        workspace: AgentWorkspace? = nil,
        executionPolicy: AgentExecutionPolicy = .autonomousWorkspace,
        authority: (any Authority)? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        contextWindow: Int? = nil
    ) async throws -> any ModelEndpoint {
        try await running().router.endpoint(
            for: model,
            agentID: agentID,
            workspace: workspace,
            executionPolicy: executionPolicy,
            authority: authority,
            reasoningEffort: reasoningEffort,
            contextWindow: contextWindow
        )
    }

    /// An agent's model that hears: asked on a node its provider can run on, as its other models
    /// are, wherever the agent is.
    package func hearing(for model: String, agentID: AgentID) async throws(ModelRouterError) -> RunnerHearing {
        let parsed: AgentModel
        do {
            parsed = try AgentModel(model)
        } catch {
            throw .invalidModel(error)
        }
        do {
            let system = try running().system
            return RunnerHearing(
                runner: try await Runner.of(agentID, provider: parsed.provider, on: system), model: model,
                agentID: agentID, actorSystem: system)
        } catch {
            throw .endpointProviderFailed(parsed.provider, String(describing: error))
        }
    }

    /// An agent's model that hears someone as they speak: asked on a node its provider can run on,
    /// wherever the agent is.
    package func listening(for model: String, agentID: AgentID) async throws(ModelRouterError) -> RunnerListening {
        let parsed: AgentModel
        do {
            parsed = try AgentModel(model)
        } catch {
            throw .invalidModel(error)
        }
        do {
            let system = try running().system
            return RunnerListening(
                runner: try await Runner.of(agentID, provider: parsed.provider, on: system), model: model,
                agentID: agentID, actorSystem: system)
        } catch {
            throw .endpointProviderFailed(parsed.provider, String(describing: error))
        }
    }

    /// The model that hears someone as they speak that this node makes, with its own configuration.
    package func localListening(for model: String, agentID: AgentID) async throws -> any LiveSpeechTranscriptionModel {
        try await running().router.listening(for: model, agentID: agentID)
    }

    /// An agent's model that talks: asked on a node its provider can run on, wherever the agent is.
    package func talking(for model: String, agentID: AgentID) async throws(ModelRouterError) -> RunnerTalking {
        let parsed: AgentModel
        do {
            parsed = try AgentModel(model)
        } catch {
            throw .invalidModel(error)
        }
        do {
            let system = try running().system
            return RunnerTalking(
                runner: try await Runner.of(agentID, provider: parsed.provider, on: system), model: model,
                agentID: agentID, actorSystem: system)
        } catch {
            throw .endpointProviderFailed(parsed.provider, String(describing: error))
        }
    }

    /// The model that talks this node makes, with its own configuration: what a runner on this node
    /// asks.
    package func localTalking(for model: String, agentID: AgentID) async throws -> any SpeechSynthesisModel {
        try await running().router.talking(for: model, agentID: agentID)
    }

    /// The model that hears this node makes, with its own configuration: what a runner on this node
    /// asks.
    package func localHearing(for model: String, agentID: AgentID) async throws -> any SpeechTranscriptionModel {
        try await running().router.hearing(for: model, agentID: agentID)
    }

    // MARK: Agent directory

    /// Adds an active-agent entry to the liveness index. Failure means the
    /// index is unavailable; it does not mean the agent failed to activate.
    public func register(entry: AgentDirectoryEntry) async throws {
        let activeAgentIndex = try activeAgents()
        try await activeAgentIndex.register(entry: entry)
    }

    /// Removes an active-agent entry from the liveness index. Failure should be
    /// treated as stale discovery data, not as a lifecycle veto.
    public func unregister(agentID: AgentID) async throws {
        let activeAgentIndex = try activeAgents()
        try await activeAgentIndex.unregister(agentID: agentID)
    }

    /// Returns an active-agent entry, if the liveness index currently knows it.
    /// A `nil` result is not an existence check for the durable agent.
    public func entry(forAgentID agentID: AgentID) async throws -> AgentDirectoryEntry? {
        let activeAgentIndex = try activeAgents()
        return try await activeAgentIndex.entry(forAgentID: agentID)
    }

    public func agents(ofType role: Role) async throws -> [AgentDirectoryEntry] {
        let activeAgentIndex = try activeAgents()
        return try await activeAgentIndex.agents(ofType: role)
    }

    /// Lists currently active agents. Passivated or not-yet-reactivated agents
    /// are intentionally absent.
    public func allAgents() async throws -> [AgentDirectoryEntry] {
        let activeAgentIndex = try activeAgents()
        return try await activeAgentIndex.allAgents()
    }

    // MARK: Agent delivery

    /// Accepts a best-effort, process-local asynchronous delivery. The
    /// operation is tracked until it completes or fails; it is not persisted
    /// and may be lost if this process exits.
    public func enqueueDelivery(
        _ operation: @escaping @Sendable () async throws -> Void
    ) async -> AgentDeliveryID {
        await deliveryTracker.enqueue(operation)
    }

    public func deliveryStatus(for id: AgentDeliveryID) async -> AgentDeliveryStatus? {
        await deliveryTracker.status(for: id)
    }

    public func activeDeliveryCount() async -> Int {
        await deliveryTracker.activeDeliveryCount()
    }

    // MARK: Tool injection

    /// Returns the tools for one turn: the host's, or, without a provider,
    /// Hail's own ``agentTools(for:actorSystem:)``. An agent is offered only
    /// what's here, so a host includes Hail's tools only where it grants them.
    public func turnTools(
        for context: AgentTurnContext,
        actorSystem: ClusterSystem
    ) async throws -> TurnTools {
        guard let turnToolsProvider else {
            return TurnTools(tools: try await agentTools(for: context, actorSystem: actorSystem))
        }
        return try await turnToolsProvider(context, actorSystem)
    }

    /// Hail's own tools for the agent of `context`: the time, the files in
    /// its workspace, and messaging other agents.
    public func agentTools(
        for context: AgentTurnContext,
        actorSystem: ClusterSystem
    ) async throws(AgentRuntimeError) -> [any Tool] {
        let workspace = try await workspace(for: try await spawnConfig(for: context.agentID))
        return [
            NowTool(),
            FileTool(projectRoot: URL(fileURLWithPath: workspace.rootPath)),
            AgentTool(sourceAgentID: context.agentID, system: actorSystem),
        ]
    }

    // MARK: Lifecycle hooks

    public func start(_ system: ClusterSystem) async throws {
        let router = ModelRouter(
            configuration: routerConfiguration,
            modelEndpointProvider: modelEndpointProvider.map { provider in
                { @Sendable request in try await provider(request, system) }
            },
            speechModelProvider: speechModelProvider.map { provider in
                { @Sendable model, agentID in try await provider(model, agentID, system) }
            }
        )
        let activeAgents = try await system.singleton.host(name: "\(Self.pluginKey)_active_index") {
            ActiveAgentIndex(actorSystem: $0)
        }
        self.state = .running(system, router: router, activeAgents: activeAgents)
    }

    public func stop(_ system: ClusterSystem) async {
        await deliveryTracker.cancelAll()
        self.state = .stopped
    }

    /// Its node and the node's model router, while it runs.
    private func running() throws(AgentRuntimeError) -> (system: ClusterSystem, router: ModelRouter) {
        guard case .running(let system, let router, _) = state else {
            throw .configurationError("The agent runtime isn't running on a node.")
        }
        return (system, router)
    }

    /// The cluster's index of active agents, while it runs.
    private func activeAgents() throws(AgentDirectoryError) -> ActiveAgentIndex {
        guard case .running(_, _, let activeAgents) = state else { throw .unavailable }
        return activeAgents
    }

    nonisolated public func onActorReady<Act: DistributedActor>(_ actor: Act) where Act.ID == ClusterSystem.ActorID {}

    nonisolated public func onResignID(_ id: DistributedCluster.ClusterSystem.ActorID) {}
}

// MARK: - Cluster system access

extension ClusterSystem {
    public var agentRuntime: AgentRuntimePlugin {
        let key = AgentRuntimePlugin.pluginKey
        guard let plugin = self.settings.plugins[key] else {
            fatalError("No plugin found for key: [\(key)], installed plugins: \(self.settings.plugins)")
        }
        return plugin
    }
}

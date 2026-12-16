public import ScopedEffect

/// The application context needed to select an agent's models for one turn. Selection is
/// performed again for every turn.
public struct ModelSelectionRequest: Sendable {
    public let agentID: AgentID

    public init(
        agentID: AgentID
    ) {
        self.agentID = agentID
    }
}

/// Everything a host needs to construct an endpoint that Hail does not own.
/// Returning `nil` delegates to Hail's built-in provider routing.
public struct ModelEndpointRequest: Sendable {
    public let model: String
    /// The optional host-selected effort and its wire representation.
    public let reasoning: ReasoningEffortSelection?
    public let agentID: AgentID
    /// Resolved workspace context for host/process-backed endpoints. HTTP
    /// model endpoints can ignore it.
    public let workspace: AgentWorkspace?
    public let executionPolicy: AgentExecutionPolicy
    public let authority: (any Authority)?
    /// What's known about the model: what the endpoint made for it is to state it takes.
    public let capabilities: ModelCapabilities
    /// How many tokens the agent runs the model with, as it chose: none, and it's run with what
    /// it's given where it runs.
    public let contextWindow: Int?

    public init(
        model: String,
        agentID: AgentID,
        workspace: AgentWorkspace? = nil,
        executionPolicy: AgentExecutionPolicy,
        authority: (any Authority)?,
        reasoning: ReasoningEffortSelection? = nil,
        capabilities: ModelCapabilities = .unknown,
        contextWindow: Int? = nil
    ) {
        self.model = model
        self.capabilities = capabilities
        self.contextWindow = contextWindow
        self.reasoning = reasoning
        self.agentID = agentID
        self.workspace = workspace
        self.executionPolicy = executionPolicy
        self.authority = authority
    }
}

/// Host-owned extension point for model providers not built into Hail.
public typealias ModelEndpointProvider =
    @Sendable (ModelEndpointRequest) async throws -> (any ModelEndpoint)?

public import HailCore
public import VirtualActors

/// How a host names its agents among its actors: the one id an agent is asked for by, and the
/// agent that id is.
///
/// An agent is one actor, with one id, however it's referred to: by its agent id, as Hail's own
/// tools know it, or by a path of the host's, as the host's other actors do. Both resolve here to
/// the same id, so whoever asks reaches the same agent, and nothing but the id says which agent an
/// actor is. Each is worked out from the other alone, with nothing looked up, so every node agrees.
public struct AgentNaming: Sendable {
    /// The id the agent `agentID` is asked for by.
    public let id: @Sendable (AgentID) -> VirtualActorID
    /// The agent the actor asked for by `id` is: none for an id that's no agent's.
    public let agentID: @Sendable (VirtualActorID) -> AgentID?

    public init(
        id: @escaping @Sendable (AgentID) -> VirtualActorID,
        agentID: @escaping @Sendable (VirtualActorID) -> AgentID?
    ) {
        self.id = id
        self.agentID = agentID
    }

    /// An agent's id among the host's actors is its agent id, as written.
    public static let byItsAgentID = AgentNaming(
        id: { VirtualActorID(rawValue: $0.rawValue) },
        agentID: { AgentID(rawValue: $0.rawValue) })
}

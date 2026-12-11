public import AnyLanguageModel
public import Distributed
public import DistributedCluster
public import HailCore
import HailModelRuntime

/// A distributed callback handle that lets an agent push live updates to a
/// caller without the caller conforming to a generic peer protocol.
///
/// `AgentConnection` is intentionally dumb: it only holds a closure. The caller
/// creates it on its own node, gives it to the agent with each input, and consumes
/// updates through the closure, as ``Agent/streamResponse(to:id:generating:)`` does.
/// Updates include typed structured partial snapshots as well as the final result,
/// each with the turn it's of.
public distributed actor AgentConnection<Output>
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
    public typealias ActorSystem = ClusterSystem

    private let onUpdate: @Sendable (AgentRunUpdate<Output>) async throws -> Void

    public init(
        actorSystem: ClusterSystem,
        onUpdate: @escaping @Sendable (AgentRunUpdate<Output>) async throws -> Void
    ) {
        self.actorSystem = actorSystem
        self.onUpdate = onUpdate
    }

    public distributed func broadcast(_ update: AgentRunUpdate<Output>) async throws {
        try await onUpdate(update)
    }

    /// `updates`, handed over in one call, each in turn as if sent alone: a turn sends what's waited
    /// while its caller took the last of them.
    public distributed func broadcast(_ updates: [AgentRunUpdate<Output>]) async throws {
        for update in updates { try await onUpdate(update) }
    }
}

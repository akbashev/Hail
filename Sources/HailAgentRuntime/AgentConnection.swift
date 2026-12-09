public import AnyLanguageModel
public import Distributed
public import DistributedCluster
public import HailCore
import HailModelRuntime

/// A distributed callback handle that lets an agent push live updates to a
/// caller without the caller conforming to a generic peer protocol.
///
/// `AgentConnection` is intentionally dumb: it only holds a closure. The caller
/// creates it, passes it to ``Agent/stream(_:through:)``, and consumes
/// updates through the closure or via ``AgentStream``. Updates include typed
/// structured partial snapshots as well as the final result, each with the turn it's of.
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

/// Local convenience wrapper that exposes an `AsyncStream` of ``AgentRunUpdate``
/// together with the ``AgentConnection`` that feeds it.
///
/// This matches the `seamless-llms` pattern: callers pull updates from a stream
/// created on their own node, while the distributed actor reference is what gets
/// passed to the remote agent.
public actor AgentStream<Output>
where Output: Codable & Sendable, Output: Generable, Output.PartiallyGenerated: Codable & Sendable {
    // Immutable and safe to read from outside the actor.
    public nonisolated let connection: AgentConnection<Output>
    public nonisolated let updates: AsyncStream<AgentRunUpdate<Output>>
    private nonisolated let continuation: AsyncStream<AgentRunUpdate<Output>>.Continuation
    private nonisolated let replies = TurnReplies<Output>()

    public init(actorSystem: ClusterSystem) {
        let (stream, continuation) = AsyncStream<AgentRunUpdate<Output>>.makeStream()
        self.updates = stream
        self.continuation = continuation
        let replies = replies
        self.connection = AgentConnection(actorSystem: actorSystem) { [continuation] update in
            replies.saw(update)
            continuation.yield(update)
        }
    }

    public nonisolated func finish() {
        continuation.finish()
    }
}

extension AgentStream {
    /// Sends a typed input through this stream's connection. Live updates are
    /// yielded to ``updates``; structured partial snapshots appear as
    /// ``AgentRunEvent/modelOutputPartialUpdated(content:at:)`` events and the
    /// final response appears as a `AgentRunEvent.responseRecorded` event.
    ///
    /// It returns once the agent is idle after the turn it went into, throwing what the turn failed
    /// with; a caller that stops waiting stops the turn.
    public func send<Input: ConvertibleToGeneratedContent & Codable & Sendable>(
        _ input: Input,
        to agent: Agent
    ) async throws {
        guard case .taken(let turn) = try await agent.receive(input, id: InputID(), through: connection) else {
            throw AgentRuntimeError.busy(.responding)
        }
        _ = try await withTaskCancellationHandler {
            try await replies.reply(of: turn)
        } onCancel: {
            Task { try? await agent.stop(turn) }
        }
    }
}

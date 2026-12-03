package import AnyLanguageModel
package import Distributed
package import DistributedCluster
import HailCore

/// A model request's way back to the turn that sent it, while the request runs on another node:
/// the model's events arrive through it, and each tool call the model makes is answered by the
/// turn, which has the tools. It lives as long as the request.
///
/// The turn reads the same events it would from a model on its own node, so it can't tell the
/// difference.
package distributed actor ModelConnection<Output>
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
    package typealias ActorSystem = ClusterSystem

    private let events: AsyncStream<ModelEvent<Output>>.Continuation

    init(actorSystem: ClusterSystem, events: AsyncStream<ModelEvent<Output>>.Continuation) {
        self.actorSystem = actorSystem
        self.events = events
    }

    distributed func activity(_ activity: ModelActivity) {
        events.yield(.activity(activity))
    }

    distributed func partial(_ content: GeneratedContent) {
        events.yield(.partialUpdated(content))
    }

    distributed func usage(_ usage: ModelUsage) {
        events.yield(.usage(usage))
    }

    distributed func contextUsage(_ usage: ContextUsage) {
        events.yield(.contextUsage(usage))
    }

    distributed func generated(_ output: Output) {
        events.yield(.generated(output))
    }

    distributed func failed(_ error: ModelEndpointError) {
        events.yield(.failed(error))
    }

    /// A tool call the model made, answered by the turn as it answers one from a model on its own
    /// node: `nil` once the turn has stopped listening, and the request is over.
    distributed func call(_ call: ToolCall) async -> ToolAnswer.Crossing? {
        let (reply, answer) = ToolReply.awaiting()
        switch events.yield(.toolCall(ModelToolCall(call: call, reply: reply))) {
        case .terminated: return nil
        case .enqueued, .dropped: return await answer.first(where: { _ in true })?.crossing
        @unknown default: return nil
        }
    }
}

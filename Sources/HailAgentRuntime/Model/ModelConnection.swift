package import AnyLanguageModel
package import Distributed
package import DistributedCluster
import HailCore

/// A model request's way back to the turn that sent it, while the request runs on another node:
/// made by the turn's endpoint, on the turn's node, for one request, and passed to the runner, which
/// tells it each thing the model does, one short call each. The turn reads the same events it would
/// from a model on its own node, so it can't tell the difference.
///
/// A tool call the model makes reaches the turn through it, and the turn's answer goes back to the
/// runner, where the model waits for it: neither side waits on a call to the other for as long as a
/// tool runs. It lives until the runner says the request is over, or the turn stops listening.
package distributed actor ModelConnection<Output>
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
    package typealias ActorSystem = ClusterSystem

    private let events: AsyncStream<ModelEvent<Output>>.Continuation
    /// Told how the request ends, as the runner says it's over, or can't be reached.
    private let ending: AsyncStream<ModelRequestEnding>.Continuation
    /// The runner the request runs on, which the model's tool calls are answered to.
    private let runner: Runner

    init(
        actorSystem: ClusterSystem, events: AsyncStream<ModelEvent<Output>>.Continuation,
        ending: AsyncStream<ModelRequestEnding>.Continuation, runner: Runner
    ) {
        self.actorSystem = actorSystem
        self.events = events
        self.ending = ending
        self.runner = runner
    }

    distributed func activity(_ activity: ModelActivity) {
        events.yield(.activity(activity))
    }

    distributed func partial(_ content: GeneratedContent) {
        events.yield(.partialUpdated(content))
    }

    distributed func added(_ frame: Frame, at index: Int) {
        events.yield(.added(frame, at: index))
    }

    distributed func toolRound(_ round: ToolRound) {
        events.yield(.toolRound(round))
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

    /// A tool call the model made: the turn runs it as one from a model on its own node, and its
    /// answer goes back to the runner. It returns at once. Once the turn has stopped listening, the
    /// request is over, and nothing is answered.
    distributed func call(_ call: ToolCall) {
        let (reply, answer) = ToolReply.awaiting()
        guard case .enqueued = events.yield(.toolCall(ModelToolCall(call: call, reply: reply))) else { return }
        Task {
            guard let answered = await answer.first(where: { _ in true }) else { return }
            do {
                try await runner.answer(answered.crossing, toCall: call.id, through: self)
            } catch {
                // The runner is gone, and the model with it.
                ending.yield(.runnerGone)
            }
        }
    }

    /// The request is over: nothing more comes through it.
    distributed func finished() {
        ending.yield(.finished)
    }
}

/// How a model request run on another node ends: the runner says it's over; whoever asked stopped
/// listening, and the runner is told to stop; or the runner can't be reached, and the request fails.
enum ModelRequestEnding: Sendable {
    case finished
    case cancelled
    case runnerGone
}

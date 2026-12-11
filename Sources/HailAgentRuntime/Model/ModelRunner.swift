package import AnyLanguageModel
package import Distributed
package import DistributedCluster
package import HailCore
import HailModelRuntime
import Logging
import ScopedEffect
import Synchronization
public import VirtualActors

extension NodeTag {
    /// A node with Apple's on-device model: Foundation Models.
    public static let foundationModels: NodeTag = "foundation-models"
    /// A node that runs models from files of its own, with llama.cpp.
    public static let localModels: NodeTag = "local-models"
}

/// What this node has for models, decided when it's built: give it to the node's `VirtualNode`
/// as its tags, so the runners that need them can be placed on it.
public enum HailNodeTags {
    public static var current: Set<NodeTag> {
        var tags: Set<NodeTag> = []
        #if canImport(FoundationModels)
            tags.insert(.foundationModels)
        #endif
        #if Llama
            tags.insert(.localModels)
        #endif
        return tags
    }
}

/// What an agent's model is, as far as the agent needs to know before it asks: how much it reads
/// at once, and whether it counts a request's tokens exactly.
package struct ModelRunnerEndpoint: Codable, Sendable, Equatable {
    package enum TokenCounting: Codable, Sendable, Equatable {
        case exact
        case unavailable
    }

    package let contextWindow: Int?
    package let tokenCounting: TokenCounting
}

/// What an agent asks its runner to make: the model it uses, and how.
package struct ModelRunnerTarget: Codable, Sendable, Equatable {
    package let model: String
    package let agentID: AgentID
    package let executionPolicy: AgentExecutionPolicy
    package let reasoningEffort: ReasoningEffort?
}

/// Runs an agent's model requests on a node that can run its model: Apple's on a node with
/// Foundation Models, a llama.cpp model on one with local models, any other on any node.
///
/// A runner holds nothing of the agent's: each request brings its history, the descriptions of the
/// tools it offers, and the connection back to the turn, which runs the tools. Every call to it
/// returns at once, a model's reply taking far longer than a call to another node may: what the
/// model does goes back through the connection, one short call each, and the turn sends each tool
/// call's answer back the same way. Its model is made from the node's configuration, so keys stay on
/// the nodes that have them. It runs a model and takes no action, so its authority grants nothing.
/// It stays active while it runs a request.
@VirtualActor
package distributed actor ModelRunner {
    package typealias ActorSystem = ClusterSystem

    private let runs = ModelRuns()

    package distributed func endpoint(for target: ModelRunnerTarget) async throws -> ModelRunnerEndpoint {
        try await RunningModel.endpoint(for: target, on: actorSystem)
    }

    package distributed func countTokens(
        _ entries: [Transcript.Entry], tools: [ToolDefinition], for target: ModelRunnerTarget
    ) async throws -> Int {
        try await RunningModel.countTokens(entries, tools: tools, for: target, on: actorSystem)
    }

    package distributed func start<Output>(
        _ request: ModelRunnerRequest, for target: ModelRunnerTarget, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.start(request, for: target, through: connection, on: actorSystem)
    }

    package distributed func answer<Output>(
        _ answer: ToolAnswer.Crossing, toCall call: String, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.answer(answer, toCall: call, through: connection.id)
    }

    package distributed func cancel<Output>(_ connection: ModelConnection<Output>)
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.cancel(connection.id)
    }

    /// Active while it runs a request.
    package func shouldDeactivate() async -> Bool { runs.isIdle }
}

/// ``ModelRunner`` on a node with Apple's Foundation Models.
@VirtualActor
package distributed actor FoundationModelRunner {
    package typealias ActorSystem = ClusterSystem

    private let runs = ModelRuns()

    package static var placement: Placement { .require([.foundationModels]) }

    package distributed func endpoint(for target: ModelRunnerTarget) async throws -> ModelRunnerEndpoint {
        try await RunningModel.endpoint(for: target, on: actorSystem)
    }

    package distributed func countTokens(
        _ entries: [Transcript.Entry], tools: [ToolDefinition], for target: ModelRunnerTarget
    ) async throws -> Int {
        try await RunningModel.countTokens(entries, tools: tools, for: target, on: actorSystem)
    }

    package distributed func start<Output>(
        _ request: ModelRunnerRequest, for target: ModelRunnerTarget, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.start(request, for: target, through: connection, on: actorSystem)
    }

    package distributed func answer<Output>(
        _ answer: ToolAnswer.Crossing, toCall call: String, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.answer(answer, toCall: call, through: connection.id)
    }

    package distributed func cancel<Output>(_ connection: ModelConnection<Output>)
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.cancel(connection.id)
    }

    /// Active while it runs a request.
    package func shouldDeactivate() async -> Bool { runs.isIdle }
}

/// ``ModelRunner`` on a node that runs models from its own files.
@VirtualActor
package distributed actor LocalModelRunner {
    package typealias ActorSystem = ClusterSystem

    private let runs = ModelRuns()

    package static var placement: Placement { .require([.localModels]) }

    package distributed func endpoint(for target: ModelRunnerTarget) async throws -> ModelRunnerEndpoint {
        try await RunningModel.endpoint(for: target, on: actorSystem)
    }

    package distributed func countTokens(
        _ entries: [Transcript.Entry], tools: [ToolDefinition], for target: ModelRunnerTarget
    ) async throws -> Int {
        try await RunningModel.countTokens(entries, tools: tools, for: target, on: actorSystem)
    }

    package distributed func start<Output>(
        _ request: ModelRunnerRequest, for target: ModelRunnerTarget, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.start(request, for: target, through: connection, on: actorSystem)
    }

    package distributed func answer<Output>(
        _ answer: ToolAnswer.Crossing, toCall call: String, through connection: ModelConnection<Output>
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.answer(answer, toCall: call, through: connection.id)
    }

    package distributed func cancel<Output>(_ connection: ModelConnection<Output>)
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        runs.cancel(connection.id)
    }

    /// Active while it runs a request.
    package func shouldDeactivate() async -> Bool { runs.isIdle }
}

/// A model request as it travels to a runner: what the model reads, without the agent's tools
/// themselves, which stay with the turn.
package struct ModelRunnerRequest: Codable, Sendable {
    package let entries: [Transcript.Entry]
    package let reasoning: ModelReasoningOverride
    package let toolCallsLeft: Int?
    package let tools: [ToolDefinition]
    package let purpose: ModelRequestPurpose
}

/// The requests a runner runs, each by the connection it answers through: the request's task, and
/// the answers its model waits for to its tool calls. Kept by the runner while it's active.
final class ModelRuns: Sendable {
    private struct Running {
        var tasks: [ClusterSystem.ActorID: Task<Void, Never>] = [:]
        var calls: [ClusterSystem.ActorID: [String: ToolReply]] = [:]
    }

    private let running = Mutex(Running())

    /// Whether it runs nothing: a runner that doesn't may be deactivated.
    var isIdle: Bool { running.withLock { $0.tasks.isEmpty } }

    /// `request` run on this node, answered through `connection`, until it's over or cancelled.
    func start<Output>(
        _ request: ModelRunnerRequest, for target: ModelRunnerTarget, through connection: ModelConnection<Output>,
        on system: ClusterSystem
    )
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        let id = connection.id
        running.withLock {
            $0.tasks[id] = Task {
                await RunningModel.run(request, for: target, through: connection, keeping: self, on: system)
                self.running.withLock {
                    $0.tasks[id] = nil
                    $0.calls[id] = nil
                }
            }
        }
    }

    /// The model's call `call`, in the request answered through `connection`, waits for `reply`.
    func waits(_ reply: ToolReply, forCall call: String, through connection: ClusterSystem.ActorID) {
        running.withLock { $0.calls[connection, default: [:]][call] = reply }
    }

    /// The turn's answer to the model's call `call`: none waits for it once the request is over.
    func answer(_ answer: ToolAnswer.Crossing, toCall call: String, through connection: ClusterSystem.ActorID) {
        running.withLock { $0.calls[connection]?.removeValue(forKey: call) }?.give(ToolAnswer(answer))
    }

    /// The request answered through `connection` stopped: its model stops with it.
    func cancel(_ connection: ClusterSystem.ActorID) {
        let task = running.withLock {
            $0.calls[connection] = nil
            return $0.tasks.removeValue(forKey: connection)
        }
        task?.cancel()
    }
}

/// A runner's authority: it runs a model and takes no action, so it grants nothing.
struct NoEffects: Authority {}

/// What every runner does, wherever it's placed.
enum RunningModel {
    static func endpoint(for target: ModelRunnerTarget, on system: ClusterSystem) async throws -> ModelRunnerEndpoint {
        let endpoint = try await make(target, on: system)
        return ModelRunnerEndpoint(
            contextWindow: endpoint.effectiveContextWindow,
            tokenCounting: {
                switch endpoint.tokenCounting {
                case .available: .exact
                case .unavailable: .unavailable
                }
            }()
        )
    }

    static func countTokens(
        _ entries: [Transcript.Entry], tools: [ToolDefinition], for target: ModelRunnerTarget, on system: ClusterSystem
    ) async throws -> Int {
        switch try await make(target, on: system).tokenCounting {
        case .available(let count):
            do {
                return try await count(entries, tools)
            } catch {
                throw ModelEndpointError.requestFailed("Counting the request's tokens failed: \(error)")
            }
        case .unavailable:
            throw ModelEndpointError.configuration("\(target.model) doesn't count tokens exactly.")
        }
    }

    /// Runs the request on this node's model, telling `connection` each thing it does, one short
    /// call each. A tool call's answer comes back to `runs`, where the model waits for it. A
    /// connection that can't be told any more ends the run: no one waits for it.
    static func run<Output>(
        _ request: ModelRunnerRequest,
        for target: ModelRunnerTarget,
        through connection: ModelConnection<Output>,
        keeping runs: ModelRuns,
        on system: ClusterSystem
    ) async
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        do {
            do {
                let endpoint = try await make(target, on: system)
                let events = endpoint.stream(
                    request: ModelRequest(
                        input: (), entries: request.entries, reasoning: request.reasoning,
                        toolCallsLeft: request.toolCallsLeft),
                    tools: request.tools.map(AnyTool.init(offered:)),
                    authority: NoEffects(),
                    generating: Output.self,
                    purpose: request.purpose
                )
                for await event in events {
                    switch event {
                    case .activity(let activity): try await connection.activity(activity)
                    case .partialUpdated(let content): try await connection.partial(content)
                    case .usage(let usage): try await connection.usage(usage)
                    case .contextUsage(let usage): try await connection.contextUsage(usage)
                    case .generated(let output): try await connection.generated(output)
                    case .failed(let error): try await connection.failed(error)
                    case .toolCall(let toolCall):
                        // Kept before the turn hears of it, so an answer as quick as the call finds it.
                        runs.waits(toolCall.reply, forCall: toolCall.call.id, through: connection.id)
                        try await connection.call(toolCall.call)
                    }
                }
            } catch let error as ModelEndpointError {
                try await connection.failed(error)
            }
            // Cancelled by whoever asked: they stopped listening, and nothing is told.
            guard !Task.isCancelled else { return }
            try await connection.finished()
        } catch {
            system.log.warning(
                "A model request's connection can't be told", metadata: ["connection": "\(connection.id)", "error": "\(error)"])
        }
    }

    /// This node's endpoint for the target, made with its own configuration.
    private static func make(_ target: ModelRunnerTarget, on system: ClusterSystem) async throws -> any ModelEndpoint {
        do {
            return try await system.agentRuntime.localEndpoint(
                for: target.model,
                agentID: target.agentID,
                workspace: nil,
                executionPolicy: target.executionPolicy,
                authority: NoEffects(),
                reasoningEffort: target.reasoningEffort
            )
        } catch {
            throw ModelEndpointError.configuration("Could not resolve model endpoint: \(error)")
        }
    }

}

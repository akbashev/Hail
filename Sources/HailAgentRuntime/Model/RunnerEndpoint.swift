import AnyLanguageModel
package import DistributedCluster
package import HailCore
import Logging
import VirtualActors

/// An agent's runner: the one its model's provider can run on.
enum Runner: Sendable {
    case anyNode(ModelRunner)
    case foundationModels(FoundationModelRunner)
    case localModels(LocalModelRunner)

    /// The runner for `agentID`'s model from `provider`: one for each agent and kind of node, so an
    /// agent's requests go to one node, and agents' requests spread over every node that can take
    /// them.
    static func of(_ agentID: AgentID, provider: AgentModelProvider, on system: ClusterSystem) async throws -> Runner {
        switch provider {
        case .system:
            .foundationModels(
                try await system.virtualActors.getActor(
                    identifiedBy: VirtualActorID(rawValue: "model-runner/foundation-models/\(agentID.rawValue)"),
                    dependency: FoundationModelRunner.None()))
        case .llamaCPP:
            .localModels(
                try await system.virtualActors.getActor(
                    identifiedBy: VirtualActorID(rawValue: "model-runner/local-models/\(agentID.rawValue)"),
                    dependency: LocalModelRunner.None()))
        default:
            .anyNode(
                try await system.virtualActors.getActor(
                    identifiedBy: VirtualActorID(rawValue: "model-runner/any-node/\(agentID.rawValue)"),
                    dependency: ModelRunner.None()))
        }
    }

    func endpoint(for target: ModelRunnerTarget) async throws -> ModelRunnerEndpoint {
        switch self {
        case .anyNode(let runner): try await runner.endpoint(for: target)
        case .foundationModels(let runner): try await runner.endpoint(for: target)
        case .localModels(let runner): try await runner.endpoint(for: target)
        }
    }

    func countTokens(_ entries: [Transcript.Entry], tools: [ToolDefinition], for target: ModelRunnerTarget) async throws -> Int {
        switch self {
        case .anyNode(let runner): try await runner.countTokens(entries, tools: tools, for: target)
        case .foundationModels(let runner): try await runner.countTokens(entries, tools: tools, for: target)
        case .localModels(let runner): try await runner.countTokens(entries, tools: tools, for: target)
        }
    }

    func start<Output>(_ request: ModelRunnerRequest, for target: ModelRunnerTarget, through connection: ModelConnection<Output>) async throws
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        switch self {
        case .anyNode(let runner): try await runner.start(request, for: target, through: connection)
        case .foundationModels(let runner): try await runner.start(request, for: target, through: connection)
        case .localModels(let runner): try await runner.start(request, for: target, through: connection)
        }
    }

    func answer<Output>(_ answer: ToolAnswer.Crossing, toCall call: String, through connection: ModelConnection<Output>) async throws
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        switch self {
        case .anyNode(let runner): try await runner.answer(answer, toCall: call, through: connection)
        case .foundationModels(let runner): try await runner.answer(answer, toCall: call, through: connection)
        case .localModels(let runner): try await runner.answer(answer, toCall: call, through: connection)
        }
    }

    func cancel<Output>(_ connection: ModelConnection<Output>) async throws
    where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        switch self {
        case .anyNode(let runner): try await runner.cancel(connection)
        case .foundationModels(let runner): try await runner.cancel(connection)
        case .localModels(let runner): try await runner.cancel(connection)
        }
    }
}

/// An agent's model, as its turn sees it: each request runs on the agent's runner, wherever its
/// model can run, and comes back as the same events a model on the agent's own node gives. Tool
/// calls come back to the turn, which runs them with its authority, as it always does.
struct RunnerEndpoint: ModelEndpoint {
    let model: String
    let effectiveContextWindow: Int?
    let tokenCounting: TokenCounting
    private let runner: Runner
    private let target: ModelRunnerTarget
    private let actorSystem: ClusterSystem

    /// The endpoint for `target`'s model, as its runner describes it.
    static func make(for target: ModelRunnerTarget, provider: AgentModelProvider, on system: ClusterSystem) async throws -> RunnerEndpoint {
        let runner = try await Runner.of(target.agentID, provider: provider, on: system)
        let described = try await runner.endpoint(for: target)
        return RunnerEndpoint(
            model: target.model,
            effectiveContextWindow: described.contextWindow,
            tokenCounting: {
                switch described.tokenCounting {
                case .unavailable:
                    return .unavailable
                case .exact:
                    return .available { entries, tools throws(AgentRuntimeError) in
                        do {
                            return try await runner.countTokens(entries, tools: tools, for: target)
                        } catch {
                            throw .infrastructureFailure("Counting the request's tokens failed: \(error)")
                        }
                    }
                }
            }(),
            runner: runner,
            target: target,
            actorSystem: system
        )
    }

    func stream<Input, Output>(
        request: ModelRequest<Input>,
        tools: [AnyTool],
        authority: any Authority,
        generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>>
    where Input: Sendable, Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Sendable {
        let sent = ModelRunnerRequest(
            entries: request.entries,
            reasoning: request.reasoning,
            toolCallsLeft: request.toolCallsLeft,
            tools: tools.map(\.schema),
            purpose: purpose
        )
        let (runner, target, system) = (runner, target, actorSystem)
        return AsyncStream { continuation in
            let (endings, ending) = AsyncStream.makeStream(of: ModelRequestEnding.self, bufferingPolicy: .bufferingNewest(1))
            let connection = ModelConnection<Output>(
                actorSystem: system, events: continuation, ending: ending, runner: runner)
            // The request's one task: it holds the connection until the request ends, however it does.
            Task {
                do {
                    try await runner.start(sent, for: target, through: connection)
                } catch {
                    continuation.yield(.failed(Self.failure(error)))
                    continuation.finish()
                    return
                }
                switch await endings.first(where: { _ in true }) {
                case .finished, nil:
                    break
                case .cancelled:
                    // Whoever asked stopped listening: the model stops too.
                    do {
                        try await runner.cancel(connection)
                    } catch {
                        system.log.warning("A model request wasn't cancelled", metadata: ["error": "\(error)"])
                    }
                case .runnerGone:
                    continuation.yield(.failed(.unavailable))
                }
                continuation.finish()
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                ending.yield(.cancelled)
            }
        }
    }

    private static func failure(_ error: any Error) -> ModelEndpointError {
        switch error {
        case let error as ModelEndpointError: error
        case is CancellationError: .cancelled
        default: .unavailable
        }
    }
}

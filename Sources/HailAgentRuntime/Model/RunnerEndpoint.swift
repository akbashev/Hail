import AnyLanguageModel
package import DistributedCluster
package import HailCore
import Logging
import VirtualActors

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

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

    func countTokens(_ entries: [ModelEntry], tools: [ToolDefinition], for target: ModelRunnerTarget) async throws -> Int {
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

    func hear(
        _ audio: Media<AudioFormat>, with model: String, for agentID: AgentID, through connection: ModelConnection<String>
    ) async throws {
        switch self {
        case .anyNode(let runner): try await runner.hear(audio, with: model, for: agentID, through: connection)
        case .foundationModels(let runner): try await runner.hear(audio, with: model, for: agentID, through: connection)
        case .localModels(let runner): try await runner.hear(audio, with: model, for: agentID, through: connection)
        }
    }

    func listen(with model: String, for agentID: AgentID, through connection: ModelConnection<String>) async throws {
        switch self {
        case .anyNode(let runner): try await runner.listen(with: model, for: agentID, through: connection)
        case .foundationModels(let runner): try await runner.listen(with: model, for: agentID, through: connection)
        case .localModels(let runner): try await runner.listen(with: model, for: agentID, through: connection)
        }
    }

    func hear(more piece: Media<AudioFormat>?, through connection: ModelConnection<String>) async throws {
        switch self {
        case .anyNode(let runner): try await runner.hear(more: piece, through: connection)
        case .foundationModels(let runner): try await runner.hear(more: piece, through: connection)
        case .localModels(let runner): try await runner.hear(more: piece, through: connection)
        }
    }

    func talk(with model: String, for agentID: AgentID, through connection: ModelConnection<String>) async throws {
        switch self {
        case .anyNode(let runner): try await runner.talk(with: model, for: agentID, through: connection)
        case .foundationModels(let runner): try await runner.talk(with: model, for: agentID, through: connection)
        case .localModels(let runner): try await runner.talk(with: model, for: agentID, through: connection)
        }
    }

    func say(_ text: String?, through connection: ModelConnection<String>) async throws {
        switch self {
        case .anyNode(let runner): try await runner.say(text, through: connection)
        case .foundationModels(let runner): try await runner.say(text, through: connection)
        case .localModels(let runner): try await runner.say(text, through: connection)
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

/// An agent's model that hears, as the agent reaches it: the audio is heard on the agent's runner,
/// wherever its model can run, and the words come back in short calls, as a model's answer does.
package struct RunnerHearing: Sendable {
    let runner: Runner
    let model: String
    let agentID: AgentID
    let actorSystem: ClusterSystem

    /// The words said in `audio`.
    func transcribe(_ audio: Media<AudioFormat>) async throws -> Text {
        let (runner, model, agentID, system) = (runner, model, agentID, actorSystem)
        let events = AsyncStream<ModelEvent<String>> { continuation in
            let (endings, ending) = AsyncStream.makeStream(of: ModelRequestEnding.self, bufferingPolicy: .bufferingNewest(1))
            let connection = ModelConnection<String>(
                actorSystem: system, events: continuation, ending: ending, runner: runner)
            Task {
                do {
                    try await runner.hear(audio, with: model, for: agentID, through: connection)
                } catch {
                    continuation.yield(.failed(.unavailable))
                    continuation.finish()
                    return
                }
                switch await endings.first(where: { _ in true }) {
                case .finished, nil: break
                case .cancelled: try? await runner.cancel(connection)
                case .runnerGone: continuation.yield(.failed(.unavailable))
                }
                continuation.finish()
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                ending.yield(.cancelled)
            }
        }
        for await event in events {
            switch event {
            case .generated(let words): return try Text(words)
            case .failed(let error): throw error
            default: continue
            }
        }
        throw CancellationError()
    }
}

/// An agent's model that talks, as the agent reaches it: the text goes to the agent's runner as
/// it's written, wherever its model can run, and each piece of audio comes back in a short call.
package struct RunnerTalking: Sendable {
    let runner: Runner
    let model: String
    let agentID: AgentID
    let actorSystem: ClusterSystem

    /// `text` said aloud as it arrives, each sentence once it ends: the audio, a piece at a time.
    func speak(_ text: AsyncStream<String>) -> AsyncThrowingStream<Media<AudioFormat>, any Error> {
        let (runner, model, agentID, system) = (runner, model, agentID, actorSystem)
        let (events, event) = AsyncStream.makeStream(of: ModelEvent<String>.self)
        let (endings, ending) = AsyncStream.makeStream(of: ModelRequestEnding.self, bufferingPolicy: .bufferingNewest(1))
        let connection = ModelConnection<String>(actorSystem: system, events: event, ending: ending, runner: runner)
        return AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    try await runner.talk(with: model, for: agentID, through: connection)
                } catch {
                    continuation.finish(throwing: ModelEndpointError.unavailable)
                    return
                }
                // The text goes over as it's written, in order, then its end.
                let writing = Task {
                    for await piece in text { try await runner.say(piece, through: connection) }
                    try await runner.say(nil, through: connection)
                }
                // Its audio comes back until the runner says it's over.
                let ended = Task {
                    if case .runnerGone? = await endings.first(where: { _ in true }) { event.yield(.failed(.unavailable)) }
                    event.finish()
                }
                for await event in events {
                    switch event {
                    case .added(.audio(let piece), _): continuation.yield(piece)
                    case .failed(let error):
                        writing.cancel()
                        ended.cancel()
                        continuation.finish(throwing: error)
                        return
                    default: continue
                    }
                }
                writing.cancel()
                continuation.finish()
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                work.cancel()
                event.finish()
                Task { try? await runner.cancel(connection) }
            }
        }
    }
}

/// An agent's model that hears, given audio as it comes, as the agent reaches it: each piece goes
/// to the agent's runner in a short call, wherever its model can run, and the words come back as
/// they're heard.
package struct RunnerListening: Sendable {
    let runner: Runner
    let model: String
    let agentID: AgentID
    let actorSystem: ClusterSystem

    /// Each thing said in `bytes`, which are `type`, whole, as the model makes it out, until they end
    /// and the last is heard: 16-bit samples at the rate their type says, as `audio/pcm;rate=24000`.
    /// Refused for anything else, which it doesn't hear.
    func listen(to bytes: AsyncStream<Data>, of type: MediaType) -> AsyncThrowingStream<Content, any Error> {
        let (runner, model, agentID, system) = (runner, model, agentID, actorSystem)
        let (events, event) = AsyncStream.makeStream(of: ModelEvent<String>.self)
        let (endings, ending) = AsyncStream.makeStream(of: ModelRequestEnding.self, bufferingPolicy: .bufferingNewest(1))
        let connection = ModelConnection<String>(actorSystem: system, events: event, ending: ending, runner: runner)
        return AsyncThrowingStream { continuation in
            let work = Task {
                guard type.essence == "audio/pcm", let hertz = type.parameter("rate").flatMap({ Int($0) }),
                    let rate = try? SampleRate(hertz), let mono = try? Channels(1)
                else {
                    continuation.finish(
                        throwing: AgentRuntimeError.configurationError("\(type) isn't something a model hears as it arrives."))
                    return
                }
                do {
                    try await runner.listen(with: model, for: agentID, through: connection)
                } catch {
                    continuation.finish(throwing: ModelEndpointError.unavailable)
                    return
                }
                // The audio goes over as it comes, in order, then its end.
                let giving = Task {
                    for await data in bytes {
                        try await runner.hear(
                            more: Media(.pcm16(sampleRate: rate, channels: mono), .data(data)), through: connection)
                    }
                    try await runner.hear(more: nil, through: connection)
                }
                let ended = Task {
                    if case .runnerGone? = await endings.first(where: { _ in true }) { event.yield(.failed(.unavailable)) }
                    event.finish()
                }
                for await event in events {
                    switch event {
                    // Each thing said, once it's whole; nothing said says nothing.
                    case .generated(let text):
                        if let said = try? Content(text) { continuation.yield(said) }
                    case .failed(let error):
                        giving.cancel()
                        ended.cancel()
                        continuation.finish(throwing: error)
                        return
                    default: continue
                    }
                }
                giving.cancel()
                continuation.finish()
                withExtendedLifetime(connection) {}
            }
            continuation.onTermination = { termination in
                guard case .cancelled = termination else { return }
                work.cancel()
                event.finish()
                Task { try? await runner.cancel(connection) }
            }
        }
    }
}

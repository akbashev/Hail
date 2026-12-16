public import AnyLanguageModel
public import AnySpeechModel
public import HailCore
public import ScopedEffect

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Resolves model identifiers to ``ModelEndpoint`` instances.
///
/// Every endpoint is created for one execution turn. Durable conversation state
/// is supplied by Hail; the router does not retain provider endpoints between turns.
public actor ModelRouter {
    private let modelEndpointProvider: ModelEndpointProvider?
    private let speechModelProvider: SpeechModelProvider?
    private let configuration: ModelRouterConfiguration

    /// A host's own model that hears or talks, for a model Hail doesn't make itself: one of
    /// any-speech-model's, as a host's language models are AnyLanguageModel's. What it can do, it
    /// says itself, as any of those does. `nil` leaves it to Hail's providers.
    public typealias SpeechModelProvider = @Sendable (AgentModel, AgentID) async throws -> (any SpeechModel)?

    public init(
        configuration: ModelRouterConfiguration,
        modelEndpointProvider: ModelEndpointProvider? = nil,
        speechModelProvider: SpeechModelProvider? = nil
    ) {
        self.configuration = configuration
        self.modelEndpointProvider = modelEndpointProvider
        self.speechModelProvider = speechModelProvider
    }

    /// The model that hears named `model`, for `agentID`: the host's, when it makes it; else as
    /// the configuration reaches its provider.
    package func hearing(for model: String, agentID: AgentID) async throws(ModelRouterError)
        -> any SpeechTranscriptionModel
    {
        let parsed = try Self.parseModel(effectiveModelIdentifier(model))
        guard let hears = try await speechModel(parsed, agentID: agentID, onDevice: Self.systemHearing, ifNone: { reached, name in
            OpenAISpeechTranscriptionModel(endpoint: reached, model: name)
        }) as? any SpeechTranscriptionModel else { throw .unsupportedProvider(parsed.provider.rawValue) }
        return hears
    }

    /// The model that hears someone as they speak named `model`, for `agentID`: the host's, when
    /// it makes it; else Apple's on this device, or OpenAI's realtime transcription.
    package func listening(for model: String, agentID: AgentID) async throws(ModelRouterError)
        -> any LiveSpeechTranscriptionModel
    {
        let parsed = try Self.parseModel(effectiveModelIdentifier(model))
        guard let hears = try await speechModel(parsed, agentID: agentID, onDevice: Self.systemHearing, ifNone: { reached, name in
            OpenAISpeechTranscriptionModel(endpoint: reached, model: name)
        }) as? any LiveSpeechTranscriptionModel else { throw .unsupportedProvider(parsed.provider.rawValue) }
        return hears
    }

    /// The model that talks named `model`, for `agentID`: the host's, when it makes it; else as
    /// the configuration reaches its provider.
    package func talking(for model: String, agentID: AgentID) async throws(ModelRouterError)
        -> any SpeechSynthesisModel
    {
        let parsed = try Self.parseModel(effectiveModelIdentifier(model))
        guard let talks = try await speechModel(parsed, agentID: agentID, onDevice: Self.systemTalking, ifNone: { reached, name in
            OpenAISpeechSynthesisModel(endpoint: reached, model: name)
        }) as? any SpeechSynthesisModel else { throw .unsupportedProvider(parsed.provider.rawValue) }
        return talks
    }

    /// Apple's recognizer on this device, where it has one.
    private static var systemHearing: (any SpeechModel)? {
        #if canImport(Speech) && canImport(AVFAudio)
            SystemSpeechTranscriptionModel()
        #else
            nil
        #endif
    }

    /// Apple's voice on this device, where it has one.
    private static var systemTalking: (any SpeechModel)? {
        #if canImport(AVFAudio)
            SystemSpeechSynthesisModel()
        #else
            nil
        #endif
    }

    /// The host's speech model for `model`; or Apple's on this device, `onDevice`, for the system's
    /// provider; or the one `make` makes where the configuration reaches its provider: OpenAI's, or
    /// a server compatible with it, such as Ollama's.
    private func speechModel(
        _ model: AgentModel, agentID: AgentID, onDevice: (any SpeechModel)?,
        ifNone make: (OpenAIEndpoint, String) -> any SpeechModel
    ) async throws(ModelRouterError) -> any SpeechModel {
        do {
            if let own = try await speechModelProvider?(model, agentID) { return own }
        } catch {
            throw .endpointProviderFailed(model.provider, String(describing: error))
        }
        let reached: OpenAIEndpoint
        switch model.provider {
        case .system:
            guard let onDevice else { throw .unsupportedProvider(model.provider.rawValue) }
            return onDevice
        case .openAI:
            reached = .openAI(apiKey: try configuration.apiKey(for: .openAI))
        case .openAICompatible:
            reached = .compatible(
                baseURL: try configuration.baseURL(for: .openAICompatible),
                apiKey: configuration.apiKeys[.openAICompatible])
        case .ollama:
            // Ollama speaks OpenAI's speech API under `v1`.
            reached = .compatible(
                baseURL: try configuration.baseURL(for: .ollama).appendingPathComponent("v1"),
                apiKey: configuration.apiKeys[.ollama])
        default:
            throw .unsupportedProvider(model.provider.rawValue)
        }
        return make(reached, model.id.rawValue)
    }

    /// Returns an endpoint for the given configuration.
    ///
    /// The caller owns the endpoint's execution lifetime. `authority` applies to
    /// this turn's endpoint creation.
    public func endpoint(
        for model: String,
        agentID: AgentID,
        workspace: AgentWorkspace? = nil,
        executionPolicy: AgentExecutionPolicy = .autonomousWorkspace,
        authority: (any Authority)? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        contextWindow: Int? = nil
    ) async throws(ModelRouterError) -> any ModelEndpoint {
        return try await makeEndpoint(
            for: model,
            agentID: agentID,
            workspace: workspace,
            executionPolicy: executionPolicy,
            authority: authority,
            reasoningEffort: reasoningEffort,
            contextWindow: contextWindow
        )
    }

    /// Returns the model identifier that would be used after provider rewriting.
    /// Useful for tests that want to verify routing decisions without executing
    /// a stream.
    public func resolvedModelIdentifier(for model: String) -> String {
        effectiveModelIdentifier(model)
    }

    /// Returns the model identifier that should actually be used.
    ///
    /// The router only normalizes surrounding whitespace. Model defaults are
    /// application configuration and must be resolved before this boundary.
    private func effectiveModelIdentifier(_ model: String) -> String {
        model.trimmed()
    }

    private func makeEndpoint(
        for model: String,
        agentID: AgentID,
        workspace: AgentWorkspace?,
        executionPolicy: AgentExecutionPolicy,
        authority: (any Authority)? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        contextWindow: Int? = nil
    ) async throws(ModelRouterError) -> any ModelEndpoint {
        let effectiveModel = effectiveModelIdentifier(model)
        guard !effectiveModel.isEmpty else {
            throw ModelRouterError.invalidModel(.empty)
        }
        let model = try Self.parseModel(effectiveModel)
        let provider = model.provider
        let modelName = model.id.rawValue
        let capabilities: ModelCapabilities
        do {
            capabilities = try await configuration.capabilities.capabilities(model)
        } catch {
            throw .capabilitiesUnavailable(provider, modelName, String(describing: error))
        }
        if let contextWindow, let size = capabilities.contextSize, contextWindow > size {
            throw .contextWindowBeyondModel(provider, modelName, window: contextWindow, size: size)
        }
        let reasoning = configuration.selection(for: reasoningEffort, capabilities: capabilities.reasoning)
        try configuration.validate(reasoning: reasoning, for: model, capabilities: capabilities.reasoning)
        do {
            if let endpoint = try await modelEndpointProvider?(
                ModelEndpointRequest(
                    model: effectiveModel,
                    agentID: agentID,
                    workspace: workspace,
                    executionPolicy: executionPolicy,
                    authority: authority,
                    reasoning: reasoning,
                    capabilities: capabilities,
                    contextWindow: contextWindow
                )
            ) {
                return endpoint
            }
        } catch {
            throw ModelRouterError.endpointProviderFailed(model.provider, String(describing: error))
        }
        // A provider's model runs with its whole context size, unless the agent keeps to less.
        let window = contextWindow ?? capabilities.contextSize

        switch provider {
        case .moonshot:
            let apiKey = try configuration.apiKey(for: .moonshot)
            let baseURL = try configuration.baseURL(for: .moonshot)
            return AnyLanguageModelEndpoint(
                languageModel: OpenAILanguageModel(
                    baseURL: baseURL,
                    apiKey: apiKey,
                    model: modelName
                ),
                modelIdentifier: modelName,
                temperature: configuration.temperature,
                effectiveContextWindow: window,
                answerSize: capabilities.answerSize,
                generationOptions: try Self.generationOptions(
                    provider: provider,
                    model: modelName,
                    temperature: configuration.temperature,
                    reasoning: reasoning
                ),
                failures: .openAICompatible
            )

        case .openAI:
            let apiKey = try configuration.apiKey(for: .openAI)
            return AnyLanguageModelEndpoint(
                languageModel: OpenAILanguageModel(
                    apiKey: apiKey,
                    model: modelName
                ),
                modelIdentifier: modelName,
                temperature: configuration.temperature,
                effectiveContextWindow: window,
                answerSize: capabilities.answerSize,
                generationOptions: try Self.generationOptions(
                    provider: provider,
                    model: modelName,
                    temperature: configuration.temperature,
                    reasoning: reasoning
                ),
                failures: .openAI
            )

        case .anthropic:
            let apiKey = try configuration.apiKey(for: .anthropic)
            return AnyLanguageModelEndpoint(
                languageModel: AnthropicLanguageModel(
                    apiKey: apiKey,
                    model: modelName
                ),
                modelIdentifier: modelName,
                temperature: configuration.temperature,
                effectiveContextWindow: window,
                answerSize: capabilities.answerSize,
                generationOptions: try Self.generationOptions(
                    provider: provider,
                    model: modelName,
                    temperature: configuration.temperature,
                    reasoning: reasoning
                ),
                failures: .anthropic
            )

        case .gemini:
            let apiKey = try configuration.apiKey(for: .gemini)
            return AnyLanguageModelEndpoint(
                languageModel: GeminiLanguageModel(
                    apiKey: apiKey,
                    model: modelName
                ),
                modelIdentifier: modelName,
                temperature: configuration.temperature,
                effectiveContextWindow: window,
                answerSize: capabilities.answerSize,
                generationOptions: try Self.geminiGenerationOptions(
                    model: modelName,
                    temperature: configuration.temperature,
                    reasoning: reasoning
                ),
                failures: .gemini
            )

        case .ollama:
            let baseURL = try configuration.baseURL(for: .ollama)
            // Ollama's control surface is the boolean `think` switch. Only an
            // explicit "no reasoning" selection maps onto it; graded effort
            // levels stay unsupported rather than being silently approximated.
            let think: Bool?
            switch reasoning?.encoding {
            case .none:
                think = nil
            case .disabled:
                think = false
            case .raw, .dynamic, .tokenBudget:
                throw ModelRouterError.unsupportedReasoningEffort(
                    provider: provider,
                    model: modelName,
                    effort: reasoning?.effort ?? .none
                )
            }
            // A server of your own gives its model as much memory as it's told: the agent's window,
            // or the server's own when it chose none, never the model's whole size unasked.
            return AnyLanguageModelEndpoint.ollama(
                model: modelName,
                baseURL: baseURL,
                temperature: configuration.temperature,
                context: contextWindow.map(OllamaContext.given),
                think: think
            )

        case .system:
            #if canImport(FoundationModels)
                try Self.rejectReasoningEffort(
                    reasoning,
                    provider: provider,
                    model: modelName
                )
                return AnyLanguageModelEndpoint.system(
                    model: modelName,
                    temperature: configuration.temperature,
                    contextWindow: window
                )
            #else
                throw ModelRouterError.unsupportedProvider(provider.rawValue)
            #endif

        default:
            throw ModelRouterError.unsupportedProvider(provider.rawValue)
        }
    }

    private static func parseModel(_ identifier: String) throws(ModelRouterError) -> AgentModel {
        do {
            return try AgentModel(identifier)
        } catch {
            throw ModelRouterError.invalidModel(error)
        }
    }

    public static func generationOptions(
        provider: AgentModelProvider,
        model: String,
        temperature: Double,
        reasoning: ReasoningEffortSelection?
    ) throws(ModelRouterError) -> GenerationOptions {
        var options = GenerationOptions(temperature: temperature)
        guard let reasoning else { return options }

        guard reasoning.encoding == .raw else {
            throw ModelRouterError.unsupportedReasoningEffort(
                provider: provider,
                model: model,
                effort: reasoning.effort
            )
        }

        switch provider {
        case .openAI, .moonshot, .openAICompatible:
            // OpenAI-compatible chat endpoints use the vendor's raw effort
            // value. Keeping this in `extraBody` preserves newer values such
            // as `xhigh` and `max` even when the client package's typed enum
            // has not caught up yet.
            options[custom: OpenAILanguageModel.self] = .init(
                extraBody: ["reasoning_effort": .string(reasoning.effort.rawValue)]
            )
        case .anthropic:
            options[custom: AnthropicLanguageModel.self] = .init(
                extraBody: [
                    "output_config": .object([
                        "effort": .string(reasoning.effort.rawValue)
                    ])
                ]
            )
        default:
            throw ModelRouterError.unsupportedReasoningEffort(
                provider: provider,
                model: model,
                effort: reasoning.effort
            )
        }
        return options
    }

    public static func geminiGenerationOptions(
        model: String,
        temperature: Double,
        reasoning: ReasoningEffortSelection?
    ) throws(ModelRouterError) -> GenerationOptions {
        var options = GenerationOptions(temperature: temperature)
        guard let reasoning else { return options }

        let thinking: GeminiLanguageModel.CustomGenerationOptions.Thinking
        switch reasoning.encoding {
        case .disabled:
            thinking = .disabled
        case .dynamic:
            thinking = .dynamic
        case .tokenBudget(let budget) where budget > 0:
            thinking = .budget(budget)
        case .raw, .tokenBudget(_):
            throw .unsupportedReasoningEffort(
                provider: .gemini,
                model: model,
                effort: reasoning.effort
            )
        }
        options[custom: GeminiLanguageModel.self] = .init(thinking: thinking)
        return options
    }

    private static func rejectReasoningEffort(
        _ reasoning: ReasoningEffortSelection?,
        provider: AgentModelProvider,
        model: String
    ) throws(ModelRouterError) {
        guard let reasoning else { return }
        throw .unsupportedReasoningEffort(
            provider: provider,
            model: model,
            effort: reasoning.effort
        )
    }

}

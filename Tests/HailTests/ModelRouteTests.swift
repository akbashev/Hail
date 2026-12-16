import AnySpeechModel
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import HailModelRuntime
import Testing

private func agentID(_ rawValue: String) -> AgentID {
    guard let value = AgentID(rawValue: rawValue) else {
        fatalError("Invalid test agent ID: \(rawValue)")
    }
    return value
}

@Suite("Models")
struct ModelRouteTests {
    @Test("a model contains a typed provider and model ID")
    func parsesCompleteModel() throws {
        let model = try AgentModel("gemini/gemini-2.5-pro")

        #expect(model.provider == .gemini)
        #expect(model.id == AgentModelID(rawValue: "gemini-2.5-pro"))
        #expect(model.identifier == "gemini/gemini-2.5-pro")
    }

    @Test("a model rejects incomplete serialized identifiers")
    func modelIsStrict() {
        #expect(throws: AgentModelError.empty) {
            try AgentModel("  ")
        }
        #expect(throws: AgentModelError.missingID("gemini")) {
            try AgentModel("gemini")
        }
    }

    @Test("bare providers do not select a hidden model default")
    func rejectsMissingModel() {
        #expect(throws: AgentModelError.missingID("gemini")) {
            try AgentModel("gemini")
        }
        #expect(throws: AgentModelError.missingID("gemini")) {
            try AgentModel("gemini/")
        }
    }

    @Test("custom providers remain valid model values")
    func acceptsCustomProvider() throws {
        let model = try AgentModel("mystery/model")
        #expect(model.provider == AgentModelProvider.custom("mystery"))
    }

    @Test("the built-in router rejects providers without an endpoint")
    func routerRejectsUnknownProvider() async throws {
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(temperature: 0.7)
        )
        await #expect(
            throws: ModelRouterError.unsupportedProvider("mystery")
        ) {
            try await router.endpoint(
                for: "mystery/model",
                agentID: agentID("coder-main"),
                workspace: AgentWorkspace(rootPath: "/tmp")
            )
        }
    }

    @Test("the router does not invent an application model default")
    func routerRejectsEmptyModel() async throws {
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(temperature: 0.7)
        )

        await #expect(
            throws: ModelRouterError.invalidModel(.empty)
        ) {
            try await router.endpoint(
                for: " ",
                agentID: agentID("coder-main"),
                workspace: AgentWorkspace(rootPath: "/tmp")
            )
        }
    }

    @Test("provider policy is supplied by the host")
    func providerPolicyIsExplicit() async throws {
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(temperature: 0.7)
        )

        await #expect(throws: ModelRouterError.missingAPIKey(.openAI)) {
            try await router.endpoint(
                for: "openai/gpt-test",
                agentID: agentID("coder-main"),
                workspace: AgentWorkspace(rootPath: "/tmp")
            )
        }
    }

    @Test("invalid host router policy is rejected at construction")
    func invalidProviderPolicyThrows() {
        #expect(
            throws: ModelRouterConfigurationError.invalidTemperature(-0.1)
        ) {
            try ModelRouterConfiguration(temperature: -0.1)
        }
        #expect(
            throws: ModelRouterConfigurationError.invalidBaseURL(
                .ollama,
                "file:///tmp"
            )
        ) {
            try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(fileURLWithPath: "/tmp", isDirectory: false)]
            )
        }
    }

    @Test("an Ollama model runs with the agent's window")
    func ollamaRunsWithTheAgentsWindow() async throws {
        let model = try AgentModel("ollama/qwen3.5:9b-mlx")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!],
                capabilities: .stated([model: try ModelCapabilities(contextSize: 131_072)])
            )
        )

        let endpoint = try await router.endpoint(
            for: model.rawValue, agentID: agentID("coder-main"), contextWindow: 8_192)

        #expect(endpoint.effectiveContextWindow == 8_192)
    }

    @Test("an Ollama model the agent gives no window runs with its server's, never its whole size")
    func ollamaWithoutAWindowRunsWithItsServers() async throws {
        let model = try AgentModel("ollama/qwen3.5:9b-mlx")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!],
                capabilities: .stated([model: try ModelCapabilities(contextSize: 131_072)])
            )
        )

        let endpoint = try await router.endpoint(for: model.rawValue, agentID: agentID("coder-main"))

        #expect(endpoint.effectiveContextWindow == nil)
    }

    @Test("a provider's model runs with its whole size, unless the agent keeps to less")
    func providersModelRunsWithItsSize() async throws {
        let model = try AgentModel("openai/gpt-5")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                apiKeys: [.openAI: "test-key"],
                capabilities: .stated([model: try ModelCapabilities(contextSize: 400_000, answerSize: 128_000)])
            )
        )

        let whole = try await router.endpoint(for: model.rawValue, agentID: agentID("coder-main"))
        let kept = try await router.endpoint(
            for: model.rawValue, agentID: agentID("coder-main"), contextWindow: 32_000)

        #expect(whole.effectiveContextWindow == 400_000)
        #expect(kept.effectiveContextWindow == 32_000)
    }

    @Test("a window more than the model takes is refused")
    func windowBeyondTheModelIsRefused() async throws {
        let model = try AgentModel("ollama/qwen3:8b")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!],
                capabilities: .stated([model: try ModelCapabilities(contextSize: 40_960)])
            )
        )

        await #expect(
            throws: ModelRouterError.contextWindowBeyondModel(.ollama, "qwen3:8b", window: 65_536, size: 40_960)
        ) {
            try await router.endpoint(for: model.rawValue, agentID: agentID("coder-main"), contextWindow: 65_536)
        }
    }

    @Test("capabilities that can't be are refused")
    func impossibleCapabilitiesAreRefused() {
        #expect(throws: ModelCapabilitiesError.contextSize(0)) {
            try ModelCapabilities(contextSize: 0)
        }
        #expect(throws: ModelCapabilitiesError.answerSize(-1)) {
            try ModelCapabilities(answerSize: -1)
        }
        #expect(throws: ModelCapabilitiesError.reasoningTokenBudget(0)) {
            try ModelCapabilities(
                reasoning: ModelReasoningCapabilities(levels: [
                    ModelReasoningLevel(effort: .high, encoding: .tokenBudget(0))
                ]))
        }
        #expect(throws: ModelCapabilitiesError.duplicateReasoningEffort(.high)) {
            try ModelCapabilities(
                reasoning: ModelReasoningCapabilities(levels: [
                    ModelReasoningLevel(effort: .high, encoding: .dynamic),
                    ModelReasoningLevel(effort: .high, encoding: .tokenBudget(1)),
                ]))
        }
    }

    @Test("what's stated is filled from what's reported, which is asked only for what isn't known")
    func statedIsFilledFromReported() async throws {
        let model = try AgentModel("ollama/qwen3:8b")
        let asked = AskedModels()
        let reported = ModelCapabilitiesProvider { model in
            await asked.ask(model)
            return try ModelCapabilities(contextSize: 40_960, answerSize: 40_960, abilities: [.text, .hear])
        }
        let complete = try ModelCapabilities(
            contextSize: 8_192, answerSize: 8_192, reasoning: ModelReasoningCapabilities(), abilities: [.text])

        let filled = try await ModelCapabilitiesProvider.stated([model: try ModelCapabilities(contextSize: 8_192)])
            .filled(from: reported).capabilities(model)
        let stated = try await ModelCapabilitiesProvider.stated([model: complete])
            .filled(from: reported).capabilities(model)

        #expect(filled == (try ModelCapabilities(contextSize: 8_192, answerSize: 40_960, abilities: [.text, .hear])))
        #expect(stated == complete)
        #expect(await asked.models == [model])
    }

    @Test("a model that hears or talks is the host's when it makes it, else reached where its provider is")
    func modelsThatHearAndTalk() async throws {
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7, apiKeys: [.openAI: "test-key"],
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!]),
            speechModelProvider: { model, _ in model.id.rawValue == "own" ? Hears(saying: "from the host") : nil })

        let own = try await router.hearing(for: "openai/own", agentID: agentID("coder-main"))
        #expect(try await own.transcribe(.encoded(Data("sound".utf8), .m4a), options: .init()).text == "from the host")
        _ = try await router.hearing(for: "openai/gpt-4o-transcribe", agentID: agentID("coder-main"))
        _ = try await router.talking(for: "ollama/phonon", agentID: agentID("coder-main"))
        await #expect(throws: ModelRouterError.unsupportedProvider("anthropic")) {
            _ = try await router.hearing(for: "anthropic/claude", agentID: agentID("coder-main"))
        }
    }

    @Test("stated capabilities reject unsupported effort levels")
    func rejectsEffortOutsideConfiguredCapabilities() async throws {
        let model = try AgentModel("gemini/gemini-2.5-pro")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                capabilities: .stated([
                    model: try ModelCapabilities(
                        reasoning: ModelReasoningCapabilities(supportedEfforts: [.minimal, .low, .medium, .high]))
                ])
            )
        )

        await #expect(
            throws: ModelRouterError.unsupportedReasoningEffort(
                provider: .gemini,
                model: "gemini-2.5-pro",
                effort: .xhigh
            )
        ) {
            try await router.endpoint(
                for: model.rawValue,
                agentID: agentID("coder-main"),
                workspace: AgentWorkspace(rootPath: "/tmp"),
                reasoningEffort: .xhigh
            )
        }
    }

    @Test("stated levels allow Gemini's non-string thinking controls")
    func geminiUsesConfiguredThinkingEncoding() async throws {
        let model = try AgentModel("gemini/gemini-2.5-pro")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                apiKeys: [.gemini: "test-key"],
                capabilities: .stated([
                    model: try ModelCapabilities(
                        reasoning: ModelReasoningCapabilities(levels: [
                            ModelReasoningLevel(effort: .high, encoding: .dynamic)
                        ]))
                ])
            )
        )

        let endpoint = try await router.endpoint(
            for: model.rawValue,
            agentID: agentID("coder-main"),
            workspace: AgentWorkspace(rootPath: "/tmp"),
            reasoningEffort: .high
        )
        #expect(endpoint.model == "gemini-2.5-pro")
    }

    @Test("Ollama maps the stated no-reasoning level to its think switch")
    func ollamaAcceptsDeclaredNoReasoningLevel() async throws {
        let model = try AgentModel("ollama/qwen3:8b")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!],
                capabilities: .stated([
                    model: try ModelCapabilities(
                        reasoning: ModelReasoningCapabilities(levels: [
                            ModelReasoningLevel(effort: .none, encoding: .disabled)
                        ]))
                ])
            )
        )

        let endpoint = try await router.endpoint(
            for: model.rawValue,
            agentID: agentID("memory-extractor"),
            workspace: AgentWorkspace(rootPath: "/tmp"),
            reasoningEffort: ReasoningEffort.none
        )
        #expect(endpoint is AnyLanguageModelEndpoint)
    }

    @Test("Ollama rejects graded effort instead of approximating it")
    func ollamaRejectsGradedEffort() async throws {
        let model = try AgentModel("ollama/qwen3:8b")
        let router = ModelRouter(
            configuration: try ModelRouterConfiguration(
                temperature: 0.7,
                baseURLs: [.ollama: URL(string: "http://localhost:11434")!]
            )
        )

        await #expect(
            throws: ModelRouterError.unsupportedReasoningEffort(
                provider: .ollama,
                model: "qwen3:8b",
                effort: .high
            )
        ) {
            try await router.endpoint(
                for: model.rawValue,
                agentID: agentID("coder-main"),
                workspace: AgentWorkspace(rootPath: "/tmp"),
                reasoningEffort: .high
            )
        }
    }
}

/// The models a provider of capabilities was asked about.
private actor AskedModels {
    private(set) var models: [AgentModel] = []

    func ask(_ model: AgentModel) { models.append(model) }
}

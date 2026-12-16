public import HailCore

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// Host-owned policy used by ``ModelRouter`` when constructing built-in
/// provider endpoints. Hail deliberately does not read provider environment
/// variables, select API keys, or invent provider URLs here; applications
/// resolve those values and pass them in at composition time.
public struct ModelRouterConfiguration: Sendable {
    public let temperature: Double
    public let apiKeys: [AgentModelProvider: String]
    public let baseURLs: [AgentModelProvider: URL]
    /// What's known about each model: its window, the efforts it takes, and the media it takes. A
    /// reasoning level's encoding can translate a generic effort into a provider's own control,
    /// such as Gemini's dynamic thinking.
    public let capabilities: ModelCapabilitiesProvider

    public init(
        temperature: Double,
        apiKeys: [AgentModelProvider: String] = [:],
        baseURLs: [AgentModelProvider: URL] = [:],
        capabilities: ModelCapabilitiesProvider = .unknown
    ) throws(ModelRouterConfigurationError) {
        guard temperature.isFinite, temperature >= 0 else {
            throw .invalidTemperature(temperature)
        }
        var normalizedAPIKeys: [AgentModelProvider: String] = [:]
        for (provider, key) in apiKeys {
            let normalized = key.trimmed()
            guard !normalized.isEmpty else {
                throw .emptyAPIKey(provider)
            }
            normalizedAPIKeys[provider] = normalized
        }
        for (provider, url) in baseURLs {
            guard let scheme = url.scheme?.lowercased(),
                scheme == "http" || scheme == "https",
                url.host != nil
            else {
                throw .invalidBaseURL(provider, url.absoluteString)
            }
        }
        self.temperature = temperature
        self.apiKeys = normalizedAPIKeys
        self.baseURLs = baseURLs
        self.capabilities = capabilities
    }

    func apiKey(for provider: AgentModelProvider) throws(ModelRouterError) -> String {
        guard let value = apiKeys[provider] else {
            throw .missingAPIKey(provider)
        }
        return value
    }

    func baseURL(for provider: AgentModelProvider) throws(ModelRouterError) -> URL {
        guard let value = baseURLs[provider] else {
            throw .missingProviderConfiguration(provider)
        }
        return value
    }

    func validate(
        reasoning: ReasoningEffortSelection?,
        for model: AgentModel,
        capabilities: ModelReasoningCapabilities?
    ) throws(ModelRouterError) {
        guard let reasoning, let capabilities else {
            return
        }
        guard capabilities.supports(reasoning.effort) else {
            throw .unsupportedReasoningEffort(
                provider: model.provider,
                model: model.id.rawValue,
                effort: reasoning.effort
            )
        }
    }

    func selection(
        for reasoningEffort: ReasoningEffort?,
        capabilities: ModelReasoningCapabilities?
    ) -> ReasoningEffortSelection? {
        guard let reasoningEffort else { return nil }
        guard let capabilities else {
            return ReasoningEffortSelection(effort: reasoningEffort)
        }
        return ReasoningEffortSelection(
            effort: reasoningEffort,
            encoding: capabilities.encoding(for: reasoningEffort) ?? .raw
        )
    }
}

public enum ModelRouterConfigurationError: Error, Sendable, Equatable {
    case invalidTemperature(Double)
    case emptyAPIKey(AgentModelProvider)
    case invalidBaseURL(AgentModelProvider, String)
}

public enum ModelRouterError: Error, Sendable, Equatable {
    case invalidModel(AgentModelError)
    case unsupportedProvider(String)
    case missingAPIKey(AgentModelProvider)
    case missingProviderConfiguration(AgentModelProvider)
    case endpointProviderFailed(AgentModelProvider, String)
    /// What's known about the model couldn't be asked of its provider.
    case capabilitiesUnavailable(AgentModelProvider, String, String)
    /// The agent's window is more than the model takes at once.
    case contextWindowBeyondModel(AgentModelProvider, String, window: Int, size: Int)
    /// The host capability profile rejected the level, or the selected
    /// built-in adapter has no representation for its configured encoding.
    case unsupportedReasoningEffort(
        provider: AgentModelProvider,
        model: String,
        effort: ReasoningEffort
    )
}

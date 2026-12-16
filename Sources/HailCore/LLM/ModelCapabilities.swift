/// What's known about a model, as a model catalog lists it: the most it takes at once and gives in
/// one answer, the reasoning efforts it takes, and what it can do. A fact
/// that isn't known is `nil`: a host states it, or the model's provider reports it, and Hail never
/// guesses it.
///
/// What isn't known means what it always has: no size to keep a request within, reasoning efforts
/// passed on as they're given, and text alone.
public struct ModelCapabilities: Sendable, Hashable {
    /// The most tokens the model takes at once. A model run on a server of your own is given only
    /// as much of it as it's told: how much is the agent's choice, its window.
    public let contextSize: Int?
    /// The most tokens one of its answers may take, thinking included.
    public let answerSize: Int?
    public let reasoning: ModelReasoningCapabilities?
    /// What it can do: text, hear, see, read, talk.
    public let abilities: Set<Ability>?

    /// - Throws: ``ModelCapabilitiesError`` for a size that isn't positive, an effort named twice,
    ///   or a token budget that isn't positive.
    public init(
        contextSize: Int? = nil,
        answerSize: Int? = nil,
        reasoning: ModelReasoningCapabilities? = nil,
        abilities: Set<Ability>? = nil
    ) throws(ModelCapabilitiesError) {
        if let contextSize, contextSize <= 0 { throw .contextSize(contextSize) }
        if let answerSize, answerSize <= 0 { throw .answerSize(answerSize) }
        var efforts = Set<ReasoningEffort>()
        for level in reasoning?.levels ?? [] {
            guard efforts.insert(level.effort).inserted else { throw .duplicateReasoningEffort(level.effort) }
            if case .tokenBudget(let budget) = level.encoding, budget <= 0 { throw .reasoningTokenBudget(budget) }
        }
        self.init(unchecked: contextSize, answerSize, reasoning, abilities)
    }

    private init(
        unchecked contextSize: Int?, _ answerSize: Int?, _ reasoning: ModelReasoningCapabilities?,
        _ abilities: Set<Ability>?
    ) {
        self.contextSize = contextSize
        self.answerSize = answerSize
        self.reasoning = reasoning
        self.abilities = abilities
    }

    /// Nothing known.
    public static let unknown = ModelCapabilities(unchecked: nil, nil, nil, nil)

    /// These, each fact that isn't known taken from `other`.
    public func filled(from other: ModelCapabilities) -> ModelCapabilities {
        ModelCapabilities(
            unchecked: contextSize ?? other.contextSize, answerSize ?? other.answerSize,
            reasoning ?? other.reasoning, abilities ?? other.abilities)
    }

    /// Whether anything isn't known.
    public var isComplete: Bool {
        contextSize != nil && answerSize != nil && reasoning != nil && abilities != nil
    }
}

/// A capability that can't be: a size that isn't positive, an effort named twice, or a token budget
/// that isn't positive.
public enum ModelCapabilitiesError: Error, Sendable, Equatable {
    case contextSize(Int)
    case answerSize(Int)
    case duplicateReasoningEffort(ReasoningEffort)
    case reasoningTokenBudget(Int)
}

/// What's known about each model: a dependency the host gives, made of what it states and what
/// providers report, as it chooses.
public struct ModelCapabilitiesProvider: Sendable {
    public var capabilities: @Sendable (AgentModel) async throws -> ModelCapabilities

    public init(capabilities: @escaping @Sendable (AgentModel) async throws -> ModelCapabilities) {
        self.capabilities = capabilities
    }

    /// Nothing known about any model.
    public static let unknown = ModelCapabilitiesProvider { _ in .unknown }

    /// What's stated for each model; nothing for any other.
    public static func stated(_ capabilities: [AgentModel: ModelCapabilities]) -> Self {
        Self { model in capabilities[model] ?? .unknown }
    }

    /// What this one knows, each fact it doesn't asked of `other`, only when there is one.
    public func filled(from other: ModelCapabilitiesProvider) -> Self {
        Self { model in
            let known = try await capabilities(model)
            guard !known.isComplete else { return known }
            return known.filled(from: try await other.capabilities(model))
        }
    }
}

/// What a model can do.
public enum Ability: String, Codable, Hashable, Sendable {
    /// Reads and writes text: answers.
    case text
    /// Turns what's said aloud into text.
    case hear
    /// Sees what's in an image.
    case see
    /// Reads a file, such as a PDF.
    case read
    /// Says text aloud.
    case talk
}

/// A model, as an agent uses it: which one, what it can do, and how it's run.
public struct Model: Hashable, Sendable {
    public let id: AgentModel
    public let abilities: Set<Ability>
    public let reasoningEffort: ReasoningEffort?
    /// How many tokens the agent runs it with, at most the model's context size: none, and it's
    /// run with what it's given where it runs.
    public let contextWindow: Int?

    public init(id: AgentModel, abilities: Set<Ability>, reasoningEffort: ReasoningEffort? = nil) {
        self.id = id
        self.abilities = abilities
        self.reasoningEffort = reasoningEffort
        self.contextWindow = nil
    }

    /// - Throws: ``NotPositive``, for a window that isn't.
    public init(
        id: AgentModel, abilities: Set<Ability>, reasoningEffort: ReasoningEffort? = nil, contextWindow: Int
    ) throws(NotPositive) {
        guard contextWindow > 0 else { throw NotPositive(value: contextWindow) }
        self.id = id
        self.abilities = abilities
        self.reasoningEffort = reasoningEffort
        self.contextWindow = contextWindow
    }
}

extension Part {
    /// The ability a model needs to be given it.
    public var needs: Ability {
        switch self {
        case .text, .structured: .text
        case .audio: .hear
        case .image: .see
        case .file: .read
        }
    }
}

extension MediaType {
    /// The ability a model needs to be given bytes of it.
    public var needs: Ability {
        switch type {
        case "audio": .hear
        case "image", "video": .see
        default: .read
        }
    }
}

extension NonEmpty where Base == [Model] {
    /// An agent's model for `ability`: the first of its models, in the order they're preferred,
    /// that has it. None, and the agent has no model that can.
    public func model(for ability: Ability) -> Model? {
        base.first { $0.abilities.contains(ability) }
    }
}

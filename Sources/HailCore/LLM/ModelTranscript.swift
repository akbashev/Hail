#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// One entry of what a model reads, in order, as Foundation Models' transcript has it: how it's to
/// behave, what's said to it, what it answered, the tools it called and what they gave back.
public enum ModelEntry: Codable, Sendable, Equatable {
    /// How it's to behave.
    case instructions(Content)
    /// What's said to it.
    case prompt(Content)
    /// What it answered.
    case response(Content)
    /// What it reasoned on its way to what it did next: given back to it while the turn it
    /// reasoned in goes on.
    case reasoning(ModelReasoning)
    /// The tools it called, at once.
    case toolCalls(ToolCallsEntry)
    /// What a tool it called gave back.
    case toolOutput(ToolOutputEntry)
}

/// What a model reasoned: shown, as its words, with any state its provider gave with them; or only
/// its provider's state, its words kept by its provider. Given back to it as it was given.
public enum ModelReasoning: Codable, Sendable, Equatable {
    case shown(Content, state: ProviderState?)
    case sealed(ProviderState)

    /// Its words, when it's shown.
    public var content: Content? {
        if case .shown(let content, _) = self { content } else { nil }
    }
}

/// A provider's own state for something its model produced, such as the signature on its
/// reasoning or a thought signature on a call: given back as it was given, never read by Hail.
public struct ProviderState: Codable, Sendable, Equatable {
    public let signature: Data?
    public let values: [String: String]

    public init(signature: Data? = nil, values: [String: String] = [:]) {
        self.signature = signature
        self.values = values
    }
}

/// Tools a model called at once, with any state its provider gave with them, and with each.
public struct ToolCallsEntry: Codable, Sendable, Equatable {
    public let calls: NonEmpty<[ToolCall]>
    public let state: ProviderState?
    /// Each call's state, by its id.
    public let callStates: [String: ProviderState]

    public init(_ calls: NonEmpty<[ToolCall]>, state: ProviderState? = nil, callStates: [String: ProviderState] = [:]) {
        self.calls = calls
        self.state = state
        self.callStates = callStates
    }
}

/// A round of tool calls a model made in a turn, as far as it isn't kept with the turn: what it
/// reasoned to make them, and its provider's state for the round and for each call. Given back to
/// it with the calls while the turn goes on, and gone with the turn.
public struct ToolRound: Codable, Sendable, Equatable {
    /// The round's first call, by its id: where the round is in the turn.
    public let firstCallID: String
    public let reasoning: [ModelReasoning]
    public let state: ProviderState?
    /// Each call's state, by its id.
    public let callStates: [String: ProviderState]

    public init(
        firstCallID: String, reasoning: [ModelReasoning] = [], state: ProviderState? = nil,
        callStates: [String: ProviderState] = [:]
    ) {
        self.firstCallID = firstCallID
        self.reasoning = reasoning
        self.state = state
        self.callStates = callStates
    }
}

/// The open turn's tool rounds, each found by the call it starts with.
public struct ToolRounds: Sendable, Equatable {
    private var rounds: [String: ToolRound] = [:]

    public init() {}

    /// It with `round`, in place of any it had starting with the same call.
    public func keeping(_ round: ToolRound) -> ToolRounds {
        var next = self
        next.rounds[round.firstCallID] = round
        return next
    }

    /// The round that starts with the call `id`, if one does.
    public func round(startingWith id: String) -> ToolRound? {
        rounds[id]
    }

    /// The state the provider gave with the call `id`, in whichever round it was made.
    public func state(ofCall id: String) -> ProviderState? {
        rounds.values.lazy.compactMap { $0.callStates[id] }.first
    }
}

/// What a tool a model called gave back: to the call it answers, by its id. A tool that gave back
/// nothing has nothing to show.
public struct ToolOutputEntry: Codable, Sendable, Equatable {
    public let callID: String
    public let toolName: String
    public let content: Content?

    public init(callID: String, toolName: String, content: Content?) {
        self.callID = callID
        self.toolName = toolName
        self.content = content
    }
}

extension ToolOutput {
    /// It as a model reads it: text, as itself; text-like data as its text; an image as itself,
    /// after what it is; any other data, described. None when it says nothing at all.
    public var content: Content? {
        let parts: [Part]
        switch self {
        case .text(let text):
            parts = [try? Text(text)].compactMap { $0 }.map(Part.text)
        case .data(let data) where data.isTextLike:
            parts = [try? Text(String(decoding: data.body, as: UTF8.self))].compactMap { $0 }.map(Part.text)
        case .data(let data):
            let described = [try? Text(textRepresentation)].compactMap { $0 }.map(Part.text)
            let image = ImageFormat.named(by: data.normalizedContentType).map { Part.image(Media($0, .data(data.body))) }
            parts = described + [image].compactMap { $0 }
        }
        return (try? NonEmpty(parts)).map(Content.init)
    }
}

extension ImageFormat {
    /// The format `mediaType`, such as `image/png`, names: none for one that isn't an image's.
    public static func named(by mediaType: String) -> ImageFormat? {
        switch mediaType {
        case "image/png": .png
        case "image/jpeg", "image/jpg": .jpeg
        case "image/heic": .heic
        case "image/webp": .webp
        case "image/gif": .gif
        default: nil
        }
    }

    /// Its media type, such as `image/png`.
    public var mediaType: String {
        switch self {
        case .png: "image/png"
        case .jpeg: "image/jpeg"
        case .heic: "image/heic"
        case .webp: "image/webp"
        case .gif: "image/gif"
        }
    }
}

public import AnyLanguageModel

/// An answer said aloud: what a caller asks an agent to generate when it wants to hear the answer.
/// Its value is the text that's said, written by the agent's model that answers as any text is;
/// its audio comes to the caller in pieces, added to the answer as the agent's model that talks
/// makes them, while the text is still being written.
public struct Spoken: Codable, Sendable, Equatable, Generable {
    public typealias PartiallyGenerated = String

    public let text: String

    public init(text: String) {
        self.text = text
    }

    /// A model writes it as it writes any text.
    public static var generationSchema: GenerationSchema { String.generationSchema }

    public init(_ content: GeneratedContent) throws {
        self.text = try String(content)
    }

    public var generatedContent: GeneratedContent { GeneratedContent(text) }
}

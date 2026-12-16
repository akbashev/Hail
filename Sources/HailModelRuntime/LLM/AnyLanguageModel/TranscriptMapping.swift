public import AnyLanguageModel
import HailCore

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Maps Hail's transcript to what an AnyLanguageModel request is made of: the instructions, the
/// history before the prompt, and the prompt the request answers. A request always answers a
/// prompt: tool calls and their outputs happen inside it, never between requests.
enum TranscriptMapping {
    struct Request {
        let instructions: Instructions?
        let history: [Transcript.Entry]
        let prompt: Prompt
        /// The prompt, as the transcript's segments.
        let promptSegments: [Transcript.Segment]
    }

    /// The request ends with something other than a prompt to answer.
    struct NoPrompt: Error, CustomStringConvertible {
        var description: String { "The request has no prompt to answer: its transcript ends with something else." }
    }

    /// A part AnyLanguageModel can't carry where it is: audio, a file, or anything but text in the
    /// instructions.
    struct UnsupportedPart: Error, CustomStringConvertible {
        enum Kind: String { case image, audio, file, structured }
        enum Place: String { case instructions, transcript, prompt }
        let kind: Kind
        let place: Place

        var description: String { "AnyLanguageModel can't carry this \(kind.rawValue) in the \(place.rawValue)." }
    }

    static func request(from entries: [ModelEntry]) throws -> Request {
        var instructions: [String] = []
        var history: [Transcript.Entry] = []
        var prompt: Content?
        for entry in entries {
            if let earlier = prompt {
                history.append(.prompt(Transcript.Prompt(segments: try segments(of: earlier, in: .transcript))))
                prompt = nil
            }
            switch entry {
            case .instructions(let content):
                instructions.append(try text(of: content))
            case .prompt(let content):
                prompt = content
            case .response, .reasoning, .toolCalls, .toolOutput:
                history += try transcript(from: [entry])
            }
        }
        guard let prompt else { throw NoPrompt() }
        return Request(
            instructions: instructions.isEmpty ? nil : Instructions(instructions.joined(separator: "\n")),
            history: history,
            prompt: try self.prompt(of: prompt),
            promptSegments: try segments(of: prompt, in: .prompt))
    }

    /// `entries` as AnyLanguageModel's transcript, whole and in order, as what counts a request's
    /// tokens reads it: it needn't end with a prompt.
    static func transcript(from entries: [ModelEntry]) throws -> [Transcript.Entry] {
        try entries.map { entry in
            switch entry {
            case .instructions(let content):
                .instructions(
                    Transcript.Instructions(segments: [.text(.init(content: try text(of: content)))], toolDefinitions: []))
            case .prompt(let content):
                .prompt(Transcript.Prompt(segments: try segments(of: content, in: .prompt)))
            case .response(let content):
                .response(Transcript.Response(assetIDs: [], segments: try segments(of: content)))
            case .reasoning(let reasoning):
                .reasoning(try transcriptReasoning(reasoning))
            case .toolCalls(let entry):
                .toolCalls(
                    Transcript.ToolCalls(
                        entry.calls.map {
                            Transcript.ToolCall(
                                id: $0.id, toolName: $0.name, arguments: $0.arguments,
                                providerMetadata: entry.callStates[$0.id]?.values)
                        },
                        providerMetadata: entry.state?.values))
            case .toolOutput(let output):
                .toolOutput(
                    Transcript.ToolOutput(
                        id: output.callID, toolName: output.toolName,
                        segments: try output.content.map { try segments(of: $0) } ?? []))
            }
        }
    }

    /// The instructions' text: instructions are only text.
    private static func text(of content: Content) throws(UnsupportedPart) -> String {
        try content.parts.map { part throws(UnsupportedPart) in
            switch part {
            case .text(let text): text.rawValue
            case .structured(let value): value.jsonString
            case .image: throw UnsupportedPart(kind: .image, place: .instructions)
            case .audio: throw UnsupportedPart(kind: .audio, place: .instructions)
            case .file: throw UnsupportedPart(kind: .file, place: .instructions)
            }
        }.joined(separator: "\n")
    }

    /// `content` as transcript segments: text, structured values, and images by their bytes.
    private static func segments(
        of content: Content, in place: UnsupportedPart.Place = .transcript
    ) throws(UnsupportedPart) -> [Transcript.Segment] {
        try content.parts.map { part throws(UnsupportedPart) in
            switch part {
            case .text(let text): .text(Transcript.TextSegment(content: text.rawValue))
            case .structured(let value): .structure(Transcript.StructuredSegment(source: "hail.content", content: value))
            case .image(let image):
                .image(imageSegment(of: image))
            case .audio: throw UnsupportedPart(kind: .audio, place: place)
            case .file: throw UnsupportedPart(kind: .file, place: place)
            }
        }
    }

    /// `content` as the prompt a request answers: its text and images, in order.
    private static func prompt(of content: Content) throws(UnsupportedPart) -> Prompt {
        Prompt(
            try content.parts.map { part throws(UnsupportedPart) -> Prompt in
                switch part {
                case .text(let text): Prompt(text.rawValue)
                case .structured(let value): Prompt(value.jsonString)
                case .image(let image):
                    switch image.source.kind {
                    case .url(let url): Prompt(Attachment(imageURL: url))
                    case .data(let data): Prompt(Attachment(imageData: data, mimeType: image.format.mediaType))
                    }
                case .audio: throw UnsupportedPart(kind: .audio, place: .prompt)
                case .file: throw UnsupportedPart(kind: .file, place: .prompt)
                }
            })
    }

    /// An image as a transcript segment: by its URL, or its bytes, as it's given.
    private static func imageSegment(of image: Media<ImageFormat>) -> Transcript.ImageSegment {
        switch image.source.kind {
        case .url(let url): Transcript.ImageSegment(url: url)
        case .data(let data): Transcript.ImageSegment(data: data, mimeType: image.format.mediaType)
        }
    }

    /// `reasoning` as the transcript gives it back to its provider: its words, and its state.
    private static func transcriptReasoning(_ reasoning: ModelReasoning) throws -> Transcript.Reasoning {
        switch reasoning {
        case .shown(let content, let state):
            Transcript.Reasoning(
                metadata: try metadata(of: state), segments: try segments(of: content), signature: state?.signature)
        case .sealed(let state):
            Transcript.Reasoning(metadata: try metadata(of: state), segments: [], signature: state.signature)
        }
    }

    /// A provider's state as a reasoning entry's metadata: each value as the content it was.
    private static func metadata(of state: ProviderState?) throws -> [String: GeneratedContent] {
        try (state?.values ?? [:]).mapValues { try GeneratedContent(json: $0) }
    }
}

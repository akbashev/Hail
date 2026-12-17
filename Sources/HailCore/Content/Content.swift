public import AnyLanguageModel

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// What's said to an agent, or by it: one or more parts, in order, as a prompt with attachments is
/// in Foundation Models.
public struct Content: Codable, Sendable, Equatable {
    public let parts: NonEmpty<[Part]>

    public init(_ parts: NonEmpty<[Part]>) {
        self.parts = parts
    }

    public init(_ first: Part, _ rest: Part...) {
        self.parts = NonEmpty(first).appending(contentsOf: rest)
    }

    /// `text`, as what's said: refused when it says nothing.
    public init(_ text: String) throws(EmptyText) {
        self.init(.text(try Text(text)))
    }

    /// `value`, a value a model can generate, said as a structured part.
    public init(structured value: some ConvertibleToGeneratedContent) {
        self.init(.structured(value.generatedContent))
    }

    /// It with `more` after its own parts.
    public func appending(_ more: Content) -> Content {
        Content(parts.appending(contentsOf: more.parts))
    }

    /// It with `parts` after its own.
    public func appending(contentsOf parts: [Part]) -> Content {
        Content(self.parts.appending(contentsOf: parts))
    }
}

/// One part of what's said: some text, an image, some audio or a file, or a structured value.
public enum Part: Codable, Sendable, Equatable {
    case text(Text)
    case image(Media<ImageFormat>)
    case audio(Media<AudioFormat>)
    case file(Media<FileFormat>)
    /// A value a model can generate, such as a typed answer.
    case structured(GeneratedContent)
}

/// Text that says something: never empty, nor only space.
public struct Text: Codable, Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String

    /// `string`, as it's written: refused when it says nothing.
    public init(_ string: String) throws(EmptyText) {
        guard !string.trimmed().isEmpty else { throw EmptyText() }
        self.rawValue = string
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        do {
            try self.init(try container.decode(String.self))
        } catch let empty as EmptyText {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: empty.description)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Text that says nothing, where some was needed.
public struct EmptyText: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public init() {}

    public var description: String { "text that says nothing" }
}

/// A piece of media in what's said, as its format and where it is: what's said to an agent gives
/// media by its URL, such as one in object storage, so nothing it keeps grows by media.
public struct Media<Format: Codable & Sendable & Hashable>: Codable, Sendable, Hashable {
    public let format: Format
    public let source: MediaSource

    public init(_ format: Format, _ source: MediaSource) {
        self.format = format
        self.source = source
    }
}

/// Where a piece of media is: at a URL; or, inside Hail, its bytes, where Hail has them, such as a
/// tool's data.
public struct MediaSource: Codable, Sendable, Hashable {
    package enum Kind: Codable, Sendable, Hashable {
        case url(URL)
        case data(Data)
    }

    package let kind: Kind

    private init(_ kind: Kind) {
        self.kind = kind
    }

    /// The media at `url`.
    public static func url(_ url: URL) -> MediaSource { MediaSource(.url(url)) }

    /// The media that's `data`, as Hail has it.
    ///
    /// Only Hail makes it, never what's said to an agent: an agent's history keeps what it's given,
    /// event by event, so media given as bytes would go into every event and snapshot that holds it,
    /// and grow without bound. Callers give media by its URL instead, and keep it where they keep
    /// things. Inside Hail, bytes are only what Hail already has in hand, such as a tool's data, or
    /// media fetched for a model that can't fetch it itself.
    package static func data(_ data: Data) -> MediaSource { MediaSource(.data(data)) }

    /// Its URL, when it's given by one.
    public var url: URL? {
        if case .url(let url) = kind { url } else { nil }
    }

    /// Its bytes, when it's bytes Hail has in hand, such as a piece of audio a model that talks
    /// just made: what a caller plays.
    public var data: Data? {
        if case .data(let data) = kind { data } else { nil }
    }
}

/// How an image is encoded.
public enum ImageFormat: String, Codable, Sendable, Hashable {
    case png
    case jpeg
    case heic
    case webp
    case gif
}

/// How audio is encoded: in a file of one of these kinds, or as raw samples, at their rate and
/// channels.
public enum AudioFormat: Codable, Sendable, Hashable {
    case wav
    case mp3
    case m4a
    case flac
    case ogg
    case webm
    /// Signed 16-bit samples, interleaved.
    case pcm16(sampleRate: SampleRate, channels: Channels)
}

/// How many samples a second audio has: some.
public struct SampleRate: Codable, Sendable, Hashable {
    public let hertz: Int

    public init(_ hertz: Int) throws(NotPositive) {
        guard hertz > 0 else { throw NotPositive(value: hertz) }
        self.hertz = hertz
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(Int.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hertz)
    }
}

/// How many channels audio has: at least one.
public struct Channels: Codable, Sendable, Hashable {
    public let count: Int

    public init(_ count: Int) throws(NotPositive) {
        guard count > 0 else { throw NotPositive(value: count) }
        self.count = count
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(Int.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(count)
    }
}

/// A count that's none, or less, where at least one was needed.
public struct NotPositive: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public let value: Int

    public var description: String { "\(value), where at least one was needed" }
}

/// What a file is, as its media type names it, such as `application/pdf`, and what it's called.
public struct FileFormat: Codable, Sendable, Hashable {
    public let mediaType: MediaType
    public let name: String?

    public init(_ mediaType: MediaType, name: String? = nil) {
        self.mediaType = mediaType
        self.name = name
    }
}

/// A media type, such as `application/pdf`.
public struct MediaType: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// Hail's own content, of any parts, in JSON.
    public static let content = MediaType(rawValue: "application/vnd.hail.content+json")
    /// A structured value, in JSON.
    public static let json = MediaType(rawValue: "application/json")
}

extension MediaType {
    /// What audio of `format` is, as a media type: raw samples say their rate, and their channels
    /// when there's more than one.
    public init(_ format: AudioFormat) {
        switch format {
        case .wav: self.init(rawValue: "audio/wav")
        case .mp3: self.init(rawValue: "audio/mpeg")
        case .m4a: self.init(rawValue: "audio/mp4")
        case .flac: self.init(rawValue: "audio/flac")
        case .ogg: self.init(rawValue: "audio/ogg")
        case .webm: self.init(rawValue: "audio/webm")
        case .pcm16(let rate, let channels):
            self.init(
                rawValue: "audio/pcm;rate=\(rate.hertz)" + (channels.count == 1 ? "" : ";channels=\(channels.count)"))
        }
    }
}

/// A message whose bytes don't read as what their media type says they are.
public struct UnreadableMessage: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public let mediaType: MediaType
    public let why: String

    public var description: String { "A message of \(mediaType) doesn't read: \(why)." }
}

extension Content {
    /// The message whose bytes are `data`, of `type`, as what's said: Hail's own content, text or a
    /// structured value as they are; an image as one; anything else as a file of its type. Refused
    /// when they don't read as their type says.
    public init(_ data: Data, of type: MediaType) throws(UnreadableMessage) {
        func unreadable(_ why: String) -> UnreadableMessage { UnreadableMessage(mediaType: type, why: why) }
        switch type.essence {
        case MediaType.content.essence:
            do {
                self = try JSONDecoder().decode(Content.self, from: data)
            } catch {
                throw unreadable("\(error)")
            }
        case MediaType.json.essence:
            guard let json = String(data: data, encoding: .utf8) else { throw unreadable("it isn't UTF-8") }
            do {
                self.init(.structured(try GeneratedContent(json: json)))
            } catch {
                throw unreadable("\(error)")
            }
        case _ where type.type == "text":
            guard let text = String(data: data, encoding: .utf8) else { throw unreadable("it isn't UTF-8") }
            do {
                self.init(.text(try Text(text)))
            } catch {
                throw unreadable("it says nothing")
            }
        case "image/png": self.init(.image(Media(.png, .data(data))))
        case "image/jpeg": self.init(.image(Media(.jpeg, .data(data))))
        case "image/heic": self.init(.image(Media(.heic, .data(data))))
        case "image/webp": self.init(.image(Media(.webp, .data(data))))
        case "image/gif": self.init(.image(Media(.gif, .data(data))))
        default: self.init(.file(Media(FileFormat(type), .data(data))))
        }
    }
}

extension Content {
    /// `answer`, a value a model generated, as what it says: its text when it's text, else the
    /// value itself. A model that answered nothing said nothing.
    public init(answer: GeneratedContent) throws(EmptyText) {
        if case .string(let text) = answer.kind {
            self.init(.text(try Text(text)))
        } else {
            self.init(.structured(answer))
        }
    }

    /// It as a value of `type`, as an answer generated as one is read back: its one text, or its
    /// one structured value. Anything else isn't one value.
    public func value<Value: ConvertibleFromGeneratedContent>(as type: Value.Type) throws -> Value {
        guard parts.count == 1 else { throw NotOneValue() }
        switch parts.first {
        case .text(let text): return try Value(GeneratedContent(text.rawValue))
        case .structured(let value): return try Value(value)
        case .image, .audio, .file: throw NotOneValue()
        }
    }
}

extension Content {
    /// It as text, for what reads only text, such as a summary or a token estimate: its text as
    /// written, a structured value as JSON, and each piece of media marked.
    public var asText: String {
        parts.map { part in
            switch part {
            case .text(let text): text.rawValue
            case .structured(let value): value.jsonString
            case .image: "[image]"
            case .audio: "[audio]"
            case .file(let file): "[file\(file.format.name.map { ": \($0)" } ?? "")]"
            }
        }.joined(separator: "\n")
    }
}

/// Content that isn't one value a model generates: more than one part, or media.
public struct NotOneValue: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public var description: String { "content that isn't one generated value" }
}

/// Anything that can be said to an agent, as Foundation Models' `PromptRepresentable` is: text,
/// content, or a structured value.
public protocol ContentRepresentable: Sendable {
    /// It, as what's said: refused when it says nothing.
    var content: Content { get throws(EmptyText) }
}

extension Content: ContentRepresentable {
    public var content: Content { self }
}

extension String: ContentRepresentable {
    public var content: Content {
        get throws(EmptyText) { Content(.text(try Text(self))) }
    }
}

extension Text: ContentRepresentable {
    public var content: Content { Content(.text(self)) }
}

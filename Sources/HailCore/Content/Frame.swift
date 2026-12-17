public import AnyLanguageModel

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// One frame of a message given to an agent, as a WebSocket's frames are, with what a WebSocket
/// leaves to whoever uses it: a message starts, saying what it is; its chunks follow; and it ends.
/// A message given at once is a start, one chunk and an end. Each frame is given under its
/// message's id, so several messages can arrive through one connection at the same time.
public enum Frame: Codable, Sendable, Equatable {
    /// A message begins: what it is.
    case start(Header)
    /// More of it.
    case chunk(Data)
    /// It's whole.
    case end
}

/// What a message is, said once, as it starts: how its chunks read, and what's said about it.
public struct Header: Codable, Sendable, Equatable {
    /// What its chunks are. Of ``MediaType/content``, each chunk is all of the message so far, and
    /// takes the place of the one before; of anything else, each adds to those before.
    public let mediaType: MediaType
    /// What's said about the message, such as who's saying it: a value of whoever gives it, which
    /// the agent reads in front of the message, whatever the message is.
    public let about: GeneratedContent?

    public init(_ mediaType: MediaType, about: GeneratedContent? = nil) {
        self.mediaType = mediaType
        self.about = about
    }
}

/// What flows in a message, chunk by chunk: a value as it's made, or media as it comes. Each kind
/// says what its chunks are, and how one travels.
public protocol Progressive: Sendable {
    associatedtype Chunk: Sendable
    /// What its chunks are, as a message's header says it.
    var mediaType: MediaType { get }
    /// `chunk`, as it travels.
    func data(_ chunk: Chunk) throws -> Data
}

/// Content as it's made: each chunk is all of it so far, and takes the place of the one before, as
/// a value being generated is given in snapshots.
public struct Snapshots: Progressive {
    public init() {}

    public var mediaType: MediaType { .content }
    public func data(_ chunk: Content) throws -> Data { try JSONEncoder().encode(chunk) }
}

/// Bytes of some media, as they come: each chunk adds to those before.
public struct Bytes: Progressive {
    public let mediaType: MediaType

    public init(mediaType: MediaType) {
        self.mediaType = mediaType
    }

    public func data(_ chunk: Data) -> Data { chunk }
}

extension Progressive where Self == Snapshots {
    /// Content, in snapshots.
    public static var content: Snapshots { Snapshots() }
}

extension Progressive where Self == Bytes {
    /// Bytes of `mediaType`.
    public static func bytes(of mediaType: MediaType) -> Bytes { Bytes(mediaType: mediaType) }
}

/// An input to an agent, as whoever gives it has it: what's said about it, and what it is, given at
/// once or as it comes. It goes to the agent as a message's frames, and what the agent takes of it,
/// once it's whole, is the input its history keeps.
public struct Input: Sendable, Identifiable {
    /// What its giver calls it: given again under the same id, it isn't answered twice.
    public let id: InputID
    public let header: Header
    package let body: Body

    /// What it is: all of it, in hand; or its chunks, as they come.
    package enum Body: Sendable {
        case whole(Data)
        case flowing(@Sendable () -> AsyncThrowingStream<Data, any Error>)
    }

    /// A message that's `chunk`, all of it, of `kind`.
    public init<Kind: Progressive>(
        id: InputID = InputID(), about: (some ConvertibleToGeneratedContent)? = GeneratedContent?.none, _ kind: Kind,
        _ chunk: Kind.Chunk
    ) throws {
        self.id = id
        self.header = Header(kind.mediaType, about: about?.generatedContent)
        self.body = .whole(try kind.data(chunk))
    }

    /// A message whose chunks, of `kind`, come as `chunks` gives them: it's whole once `chunks`
    /// ends.
    public init<Kind: Progressive, Chunks: AsyncSequence & Sendable>(
        id: InputID = InputID(), about: (some ConvertibleToGeneratedContent)? = GeneratedContent?.none, _ kind: Kind,
        _ chunks: Chunks
    ) where Chunks.Element == Kind.Chunk {
        self.id = id
        self.header = Header(kind.mediaType, about: about?.generatedContent)
        self.body = .flowing {
            AsyncThrowingStream { continuation in
                let work = Task {
                    do {
                        for try await chunk in chunks { continuation.yield(try kind.data(chunk)) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in work.cancel() }
            }
        }
    }

    /// `said`, anything that can be said to an agent, as a message given at once.
    public init(
        id: InputID = InputID(), about: (some ConvertibleToGeneratedContent)? = GeneratedContent?.none,
        _ said: some ContentRepresentable
    ) throws {
        try self.init(id: id, about: about, .content, try said.content)
    }
}

extension MediaType {
    /// Its type and subtype, without its parameters: `audio/pcm`.
    public var essence: String {
        (rawValue.split(separator: ";", maxSplits: 1).first.map { $0.trimmed() } ?? "").lowercased()
    }

    /// Its type: `audio`.
    public var type: String {
        essence.split(separator: "/").first.map(String.init) ?? ""
    }

    /// What its parameter `name` says: none when it has none of that name.
    public func parameter(_ name: String) -> String? {
        for parameter in rawValue.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmed() }
            if pair.count == 2, pair[0].lowercased() == name { return pair[1] }
        }
        return nil
    }
}

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// One frame of what's given to an agent, as a WebSocket's frames are: a message is one frame, or
/// a first frame and those that continue it, the last of which says it's the last. A first frame
/// says what it carries: content, which is always whole; or bytes, and what they are.
///
/// Bytes given this way are never kept: an agent's history holds what was said once it's whole,
/// as its models made it out.
public enum Frame: Codable, Sendable, Equatable {
    /// Content: a message in one frame.
    case content(Content)
    /// The first bytes of a message, what they are, and whether they're all of it.
    case bytes(Data, of: MediaType, final: Bool)
    /// More bytes of the message the last first frame began, and whether they're the last.
    case continuation(Data, final: Bool)
}

/// Anything that can be given to an agent as a frame: content, which anything
/// ``ContentRepresentable`` is; or a frame itself.
public protocol FrameRepresentable: Sendable {
    /// It, as the frame given: refused when it says nothing.
    var frame: Frame { get throws(EmptyText) }
}

extension Frame: FrameRepresentable {
    public var frame: Frame { self }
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

import Foundation

/// What whoever gives an agent something calls it: theirs to choose, such as a message's id. An
/// input given again under the same id is the same input: the agent doesn't answer it twice, and
/// says again how it answered it.
public struct InputID: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// An id of its own, for something given once.
    public init() {
        self.init(rawValue: UUID().uuidString)
    }

    public var description: String { rawValue }
}

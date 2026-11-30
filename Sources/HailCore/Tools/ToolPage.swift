/// What a call shows the model while it waits for the model's next call in its scope: what the
/// model reads there. What it can do there is its scope's: the tools the scope offers beside it.
public struct ToolPage: Sendable {
    public var output: ToolOutput

    public init(_ output: ToolOutput) {
        self.output = output
    }

    public static func text(_ text: String) -> ToolPage {
        ToolPage(.text(text))
    }

    public static func data(_ data: ToolData) -> ToolPage {
        ToolPage(.data(data))
    }
}

/// What a scope is called: what's open, in the model's words, such as the object being changed.
/// The tools it offers are named after it, so two open scopes can never offer the same name.
public struct ScopeName: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// A tool it offers, as the model calls it.
    public func tool(_ name: String) -> String { "\(rawValue)_\(name)" }
}

/// A tool's failure with a page of its own: what went wrong, as the model reads it.
public struct ToolPageError: Error, Sendable {
    public let page: ToolPage
    public let kind: ToolFailureKind

    public init(_ page: ToolPage, kind: ToolFailureKind = .failed) {
        self.page = page
        self.kind = kind
    }
}

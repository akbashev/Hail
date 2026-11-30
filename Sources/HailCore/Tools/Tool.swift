public import AnyLanguageModel
public import ScopedEffect

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif
/// Raw content produced by a tool. It preserves transport data and metadata;
/// interpreting the MIME type belongs to the model adapter.
public struct ToolData: Codable, Sendable, Equatable {
    public let body: Data
    public let contentType: String?
    public let source: URL?

    public init(body: Data, contentType: String? = nil, source: URL? = nil) {
        self.body = body
        self.contentType = contentType
        self.source = source
    }

    /// A normalized MIME type for provider capability checks. Unknown or
    /// missing types remain opaque binary data; no business-level media
    /// taxonomy is introduced here.
    public var normalizedContentType: String {
        contentType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map { $0.trimmed().lowercased() }
            ?? "application/octet-stream"
    }

    public var isTextLike: Bool {
        normalizedContentType.hasPrefix("text/")
            || normalizedContentType == "application/json"
            || normalizedContentType.hasSuffix("+json")
            || normalizedContentType == "application/xml"
            || normalizedContentType.hasSuffix("+xml")
    }
}

public enum ToolOutput: Codable, Sendable, Equatable {
    case text(String)
    case data(ToolData)

    /// A presentation projection for adapters that can only display text: text-like data is its
    /// text, as the transcript has it, and other data is described.
    /// The typed value remains available through ``ToolOutput`` itself.
    public var textRepresentation: String {
        switch self {
        case .text(let text):
            return text
        case .data(let data) where data.isTextLike:
            return String(decoding: data.body, as: UTF8.self)
        case .data(let data):
            let source = data.source.map { " from \($0.absoluteString)" } ?? ""
            let type = data.normalizedContentType
            return "Fetched \(data.body.count) bytes\(source) with content type \(type)."
        }
    }

    /// Converts the typed result into the model transcript representation.
    /// Raw data stays typed in the journal; only providers that cannot carry a
    /// particular media type receive its explicit textual description.
    public var transcriptSegments: [Transcript.Segment] {
        switch self {
        case .text(let text):
            return [.text(.init(content: text))]

        case .data(let data):
            if data.isTextLike {
                return [.text(.init(content: String(decoding: data.body, as: UTF8.self)))]
            }
            if data.normalizedContentType.hasPrefix("image/") {
                return [
                    .text(.init(content: textRepresentation)),
                    .image(.init(data: data.body, mimeType: data.normalizedContentType)),
                ]
            }
            return [.text(.init(content: textRepresentation))]
        }
    }

    /// The representation accepted by AnyLanguageModel's tool-output
    /// boundary. Text and textual data remain generated content; opaque
    /// binary data is rejected instead of being silently replaced with a
    /// description that the model could mistake for the actual result.
    public func modelContent() throws -> GeneratedContent {
        switch self {
        case .text(let text):
            return GeneratedContent(text)
        case .data(let data):
            guard data.isTextLike else {
                throw ToolOutputError.binaryDataNotRepresentable
            }
            return try GeneratedContent(
                json: String(decoding: data.body, as: UTF8.self)
            )
        }
    }
}

/// What a call gives back: what it did, as the agent's history keeps it, or the call it continues
/// as: a call that ends by choosing another, such as a menu, ends as that call does.
public struct CallReturn: Sendable {
    public let result: ToolOutput
    /// The call it continues as, at its place: what that call does is what this one did.
    public let continuation: Continuation?
    /// Tools of the root, offered from the next call on, each in place of the root's tool of its
    /// name or beside them: a call that changes what there is, such as what a tool chooses from,
    /// offers it again as it is now.
    public private(set) var offered: [any Tool] = []

    /// Another call, made in place of the one that returns it.
    public struct Continuation: Sendable {
        let tool: AnyTool
        let arguments: GeneratedContent
    }

    public init(_ result: ToolOutput) {
        self.result = result
        self.continuation = nil
    }

    public static func text(_ text: String) -> CallReturn {
        CallReturn(ToolOutput.text(text))
    }

    public static func data(_ data: ToolData) -> CallReturn {
        CallReturn(ToolOutput.data(data))
    }

    /// What a page shows, as a result.
    public init(_ page: ToolPage) {
        self.init(page.output)
    }

    /// The call ends as `tool`, called with `arguments`, does.
    public static func continuing(as tool: any Tool, with arguments: GeneratedContent) -> CallReturn {
        continuing(as: AnyTool(tool), with: arguments)
    }

    static func continuing(as tool: AnyTool, with arguments: GeneratedContent) -> CallReturn {
        CallReturn(continuation: Continuation(tool: tool, arguments: arguments))
    }

    private init(continuation: Continuation) {
        self.result = .text("")
        self.continuation = continuation
    }

    /// This result, offering `tools` at the root from the next call on.
    public func offering(_ tools: [any Tool]) -> CallReturn {
        var returned = self
        returned.offered += tools
        return returned
    }
}

public enum ToolOutputError: Error, Equatable, Sendable {
    case binaryDataNotRepresentable
}

/// The model input for a tool command that takes no arguments.
public struct EmptyToolInput: Generable, Sendable {
    public init() {}

    public init(_ content: GeneratedContent) throws {
        guard case .structure(let properties, _) = content.kind,
            properties.isEmpty
        else {
            throw GeneratedContentError.typeMismatch
        }
    }

    public static var generationSchema: GenerationSchema {
        GenerationSchema(
            type: Self.self,
            description: "This command takes no arguments.",
            properties: []
        )
    }

    public var generatedContent: GeneratedContent {
        GeneratedContent(properties: [:])
    }
}

public protocol Tool<Input>: Sendable {
    /// Model-facing arguments. `Generable` owns both the schema sent to the
    /// provider and conversion from provider-generated content.
    associatedtype Input: Generable & Sendable
    associatedtype Effect: ScopedEffect
    /// What the model's calls inside its scope are, for a tool that offers tools of its own while
    /// it works; `Never` for one that has its result at once.
    associatedtype Call: Sendable = Never

    var name: String { get }
    var description: String { get }
    var schema: ToolDefinition { get }
    /// An optional tool-owned restriction. The host intersects it with the
    /// lane authority before minting any effect token. Tools never receive
    /// the lane authority itself and therefore cannot widen it.
    var authorityRestriction: (any Authority)? { get }
    /// Pure: decoded model input to the concrete effect being requested.
    func effect(for input: Input) throws -> Effect

    /// Runs the call in its scope, only after the registry has authorized the effect and vended
    /// its non-escapable token. A tool that has its result at once returns it; one that needs
    /// more from the model shows it pages in `scope` and answers its calls there, then returns.
    /// What it returns is what the call did, and what comes next: links, or the page it landed on.
    func run(_ input: Input, in scope: borrowing ToolScope<Call>, token: borrowing EffectToken<Effect>) async throws
        -> CallReturn
}

extension Tool {
    public var authorityRestriction: (any Authority)? { nil }

    /// The authority its effects are checked against: the lane's, narrowed by its own restriction.
    func effective(_ authority: any Authority) -> any Authority {
        authorityRestriction.map { IntersectingAuthority([authority, $0]) } ?? authority
    }

    /// Runs a call with no model to work with: its result, or the first page its scope shows.
    public func runOutput(input: Input, authority: any Authority) async throws -> CallReturn {
        let origin = Origin.direct(ToolCall(id: UUID().uuidString, name: name, arguments: input.generatedContent))
        return try await call(self, input, authority: authority, origin: origin).resultWithoutModel()
    }
}

extension Tool {
    public var schema: ToolDefinition {
        ToolDefinition(name: name, description: description, parameters: Input.generationSchema)
    }
}

/// Tools that belong together, such as the weather's current, hourly and daily: a `@Tool` with
/// commands, or tools a host gathers. A group is a menu: the root offers it by what it's for, in a
/// sentence; calling it shows the rest and offers its tools, and choosing one is the call, made in
/// its place.
public struct ToolGroup: Tool {
    public typealias Input = EmptyToolInput
    public typealias Call = Choice

    public let name: String
    /// What it's for, whole: the menu shows it.
    public let purpose: String
    public let tools: [any Tool]

    public init(name: String, description: String, tools: [any Tool]) {
        self.name = name
        self.purpose = description
        self.tools = tools
    }

    /// The first sentence of what it's for: the rest is on its menu.
    public var description: String { Self.firstSentence(of: purpose) }

    /// One of its tools, chosen, with the arguments it's called with.
    public struct Choice: Sendable {
        let tool: AnyTool
        let arguments: GeneratedContent
    }

    public func effect(for input: EmptyToolInput) throws -> MenuEffect { MenuEffect() }

    public func run(
        _ input: EmptyToolInput, in scope: borrowing ToolScope<Choice>, token: borrowing EffectToken<MenuEffect>
    ) async throws -> CallReturn {
        let options = tools.map { tool in
            let erased = AnyTool(tool)
            let schema = erased.schema
            // Its own name, under the menu's: the menu's name is already the scope's.
            let own = schema.name.hasPrefix(name + "_") ? String(schema.name.dropFirst(name.count + 1)) : schema.name
            return ScopeOption<Choice>(
                ToolDefinition(name: own, description: schema.description, parameters: schema.parameters)
            ) { Choice(tool: erased, arguments: $0) }
        }
        await scope.show(.text(purpose), as: ScopeName(name), offering: options)
        while let event = await scope.next() {
            switch consume event {
            case .call(let call):
                let choice = call.value
                return .continuing(as: choice.tool, with: choice.arguments)
            case .turn(let turn):
                await turn.show(.text(purpose), offering: options)
            case .childEnded(let child):
                await child.pass()
            }
        }
        throw CancellationError()
    }

    /// Up to and including the first full stop that ends a sentence, or all of it.
    static func firstSentence(of text: String) -> String {
        guard let end = text.firstRange(of: ". ") else { return text }
        return String(text[..<end.lowerBound]) + "."
    }
}

/// Type-erased tool. Arguments remain AnyLanguageModel's generated value all
/// the way from the provider boundary to typed `Input` decoding; there is no
/// intermediate JSON-string representation in Hail's execution path.
public struct AnyTool: Sendable {
    public let name: String
    public let description: String
    public let schema: ToolDefinition
    /// Type erasure closes over the concrete effect type, so only this path
    /// can manufacture the matching token and invoke the tool.
    private let _call: @Sendable (GeneratedContent, any Authority, Origin) throws -> RunningCall

    public init<T: Tool>(_ tool: T) {
        self.name = tool.name
        self.description = tool.description
        self.schema = tool.schema
        self._call = { generated, authority, origin in
            try HailCore.call(tool, try T.Input(leniently: generated), authority: authority, origin: origin)
        }
    }

    /// A tool a scope offers, as the model sees it, by `name`: the scope answers its calls, so it
    /// never starts one of its own.
    init(offered schema: ToolDefinition, as name: String) {
        self.name = name
        self.description = schema.description
        self.schema = ToolDefinition(name: name, description: schema.description, parameters: schema.parameters)
        self._call = { _, _, _ in
            throw ToolError.notConfigured("\(name) is answered by the scope that offers it")
        }
    }

    /// The tool that ends the scope `name` without finishing it: the session ends it.
    init(cancelling name: ScopeName) {
        let called = name.tool(Scope.cancel)
        self.name = called
        self.description = "Ends \(name) without finishing it."
        self.schema = ToolDefinition(
            name: called, description: description, parameters: EmptyToolInput.generationSchema)
        self._call = { _, _, _ in
            throw ToolError.notConfigured("\(called) is answered by the session")
        }
    }

    /// Calls it in a scope of its own: the running call the caller talks to it through.
    func call(generatedContent: GeneratedContent, authority: any Authority, origin: Origin) throws -> RunningCall {
        try _call(generatedContent, authority, origin)
    }

    /// Runs a call with no model to work with: its result, or the first page its scope shows.
    public func runOutput(
        generatedContent: GeneratedContent,
        authority: any Authority
    ) async throws -> CallReturn {
        let origin = Origin.direct(ToolCall(id: UUID().uuidString, name: name, arguments: generatedContent))
        return try await call(generatedContent: generatedContent, authority: authority, origin: origin)
            .resultWithoutModel()
    }

}

public enum ToolError: Error, Equatable, Sendable {
    case missingArgument(String)
    case invalidArgument(String, value: String)
    case unauthorized(String)
    case notConfigured(String)
}

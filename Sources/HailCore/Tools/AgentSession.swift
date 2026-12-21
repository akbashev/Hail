public import AnyLanguageModel
public import ScopedEffect

public struct ToolExecution: Sendable {
    /// What the call did, as the history keeps it.
    public let result: ToolResult
    /// The page it landed on, as it is now: the model reads it after the result, in this request.
    public let page: ToolPage?

    public init(result: ToolResult, page: ToolPage? = nil) {
        self.result = result
        self.page = page
    }
}

/// A call that finished while no turn was running: the call, and what it came to.
public struct Arrival: Sendable, Equatable {
    public let call: ToolCall
    public let output: ToolOutput

    public init(call: ToolCall, output: ToolOutput) {
        self.call = call
        self.output = output
    }
}

/// The host's tools for one turn, and its pages: what the addresses its tools land on open to.
public struct TurnTools: Sendable {
    /// What the turn starts from: tools that stand alone, and links to pages, such as a group's.
    public var tools: [any Tool]
    public var pages: any ToolPages

    public init(tools: [any Tool] = [], pages: any ToolPages = NoToolPages()) {
        self.tools = tools
        self.pages = pages
    }

    /// Starting from `tools`, and from a link to each of `groups`, whose pages open with `pages`.
    public init(tools: [any Tool] = [], groups: [ToolGroup], pages: any ToolPages = NoToolPages()) {
        self.tools = tools + groups.map(\.link)
        self.pages = CombinedToolPages(groups + [pages])
    }
}

/// The agent's place: the pages it's on, each a call nested in the one below it, from the root up.
/// The root offers the host's tools; each page, what it links to.
///
/// Pages nest like function calls, and only one path is open: a page a call lands on, or a result
/// with links, opens on top of the page whose tool was called. Calling a tool of a page further
/// down ends the pages above it, as code goes on in the caller once a function returns: calling a
/// root tool ends them all, and landing on a page already open goes back to it. A call still
/// working is a page too. A tool the model calls that it isn't shown, the host may still have on a
/// page: that page opens, and the call is made there. Answering ends none of them: the next turn begins where the last one
/// left off.
public struct AgentSession: ~Copyable, Sendable {
    private var tools: [String: AnyTool] = [:]
    /// What the addresses calls land on open to: the host's, for this turn.
    private var pages: any ToolPages = NoToolPages()
    /// The pages open, from the one just above the root to the one on top.
    private var frames: [InnerScope] = []
    /// The turn the model is in: the turn each call it makes is opened in.
    private var turn = TurnID()

    /// The authority effect-tools are checked against at dispatch. Defaults
    /// to ``FullAuthority`` (everything open); narrower authorities are
    /// derived per agent/lane, per turn, by the runtime plugin's provider.
    public var authority: any Authority

    public init(authority: any Authority = FullAuthority()) {
        self.authority = authority
    }

    /// The root's tools for this turn, in place of the last turn's, and the host's pages: the
    /// host's tools can change between turns.
    public mutating func offer(_ turnTools: TurnTools) {
        tools = [:]
        pages = turnTools.pages
        register(tools: turnTools.tools)
    }

    /// Opens again, after the agent started again, the pages it was on, from the bottom up, each
    /// as it is now. One that's gone ends there, with what was above it.
    public mutating func restore(_ addresses: [ToolPageAddress]) async {
        for address in addresses {
            do {
                let page = try await pages.open(address)
                frames.append(
                    InnerScope(
                        Scope(
                            origin: nil, address: address, running: nil, offered: [],
                            links: page.links.map { AnyTool($0) })))
            } catch {
                return
            }
        }
    }

    /// Begins a turn where the last one left off. Each page with an address is opened again, to
    /// offer its links as they are now; one that's gone ends, with what's above it. Each call still
    /// working hears the turn, and offers what it offers now, or finishes: what it came to is
    /// returned, as what arrived since the last turn.
    public mutating func begin(_ turn: TurnID) async -> [Arrival] {
        self.turn = turn
        var arrivals: [Arrival] = []
        var level = 0
        while level < frames.count {
            let frame = frames[level]
            if let running = frame.read({ $0.running }) ?? nil {
                switch await running.channel.enter(turn) {
                case .shown(let page, let offered):
                    let links = page.links.map { AnyTool($0) }
                    frame.modify { (token: inout Scope) in
                        token.offered = offered
                        token.links = links
                    }
                case .finished(let returned):
                    // What it came to arrives with the turn, and what comes next is offered where
                    // the call was.
                    guard let origin = frame.read({ $0.origin }) ?? nil else { break }
                    _ = await ending(above: level)
                    _ = await land(returned, from: origin, keeping: level)
                    arrivals.append(Arrival(call: origin.call, output: returned.result))
                    return arrivals
                case .ended:
                    _ = await ending(above: level)
                    return arrivals
                case .failed:
                    break
                }
            } else if let address = frame.read({ $0.address }) ?? nil {
                do {
                    let page = try await pages.open(address)
                    let links = page.links.map { AnyTool($0) }
                    frame.modify { (token: inout Scope) in token.links = links }
                } catch {
                    // What the page shows is gone, or can't be reached: it can't offer its links.
                    _ = await ending(above: level)
                    return arrivals
                }
            }
            level += 1
        }
        return arrivals
    }

    /// What work started in the turn isn't finished, as the host's pages say: asked before an
    /// answer ends the turn.
    public func unfinished() async -> [String] {
        await pages.unfinished()
    }

    /// Registers every tool through the same authority-aware erased witness.
    public mutating func register<T: Tool>(_ tool: T) {
        tools[tool.name] = AnyTool(tool)
    }

    public mutating func register(tools: [any Tool]) {
        for tool in tools {
            self.tools[tool.name] = AnyTool(tool)
        }
    }

    /// Ends every page well, as a turn that ended normally does: each call still working finishes
    /// with what it has, the top one first. Only the root is left.
    public mutating func finish() async {
        let open = frames
        frames = []
        for frame in open.reversed() {
            if let token = frame.take() { await token.finish() }
        }
    }

    /// Cancels every page, as a turn that failed or was cancelled does: each call still working
    /// stops, the top one first, and is waited for. Only the root is left.
    public mutating func end() async {
        _ = await ending(above: 0)
    }

    /// The tools the model can call now: each page's, from the top down, then the root's. A name
    /// offered higher up hides the same name below.
    public func allTools() -> [AnyTool] {
        var seen: Set<String> = []
        let open = frames.reversed().flatMap { $0.read { $0.tools } ?? [] }
        let root = tools.values.sorted { $0.name < $1.name }
        return (open + root).filter { seen.insert($0.name).inserted }
    }

    public func tool(named name: String) -> AnyTool? {
        allTools().first { $0.name == name }
    }

    public func schemas(forTools toolNames: [String]? = nil) -> [ToolDefinition] {
        let all = allTools()
        guard let toolNames else { return all.map(\.schema) }
        let allowed = Set(toolNames)
        return all.filter { allowed.contains($0.name) }.map(\.schema)
    }

    /// There's no tool `name`: the tools there are, with what each does, so the model can pick.
    private func unknown(_ name: String) -> String {
        "There's no tool `\(name)`. The tools are:\n"
            + allTools().map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    }

    public mutating func execute(_ toolCalls: [ToolCall]) async throws(AgentRuntimeError) -> [ToolResult] {
        try await executeWithOutputs(toolCalls).map(\.result)
    }

    public mutating func executeWithOutputs(
        _ toolCalls: [ToolCall]
    ) async throws(AgentRuntimeError) -> [ToolExecution] {
        var executions: [ToolExecution] = []
        for call in toolCalls {
            executions.append(try await execute(call))
        }
        return executions
    }

    /// Ends the pages above the first `level`, the top one first: the addresses of those that had
    /// one, from the bottom up.
    private mutating func ending(above level: Int) async -> [ToolPageAddress] {
        guard level < frames.count else { return [] }
        let above = frames[level...]
        frames.removeSubrange(level...)
        let addresses = above.compactMap { $0.read { $0.address } ?? nil }
        for frame in above.reversed() {
            if let token = frame.take() { await token.end() }
        }
        return addresses
    }

    /// Opens `token` on top of the first `level` pages, ending any above them: only one path is
    /// open. The addresses of the pages it ended.
    private mutating func open(_ token: consuming Scope, keeping level: Int) async -> [ToolPageAddress] {
        let ended = await ending(above: level)
        frames.append(InnerScope(token))
        return ended
    }

    /// Runs one call on the page that offers its tool, the topmost that does, or at the root: the
    /// pages above it end first, as the call is made where it is.
    public mutating func execute(_ call: ToolCall) async throws(AgentRuntimeError) -> ToolExecution {
        guard
            let level = frames.lastIndex(where: { $0.read { $0.tools.contains { $0.name == call.name } } ?? false })
        else {
            guard let tool = tools[call.name] else {
                // Not shown now, the host may still have it, on a page: called there, as if the
                // model had gone to the page first.
                if let address = await pages.page(linking: call.name), let page = try? await pages.open(address),
                    let link = page.links.first(where: { $0.name == call.name })
                {
                    let ended = await open(
                        Scope(
                            origin: nil, address: address, running: nil, offered: [],
                            links: page.links.map { AnyTool($0) }),
                        keeping: 0)
                    return try await start(call, AnyTool(link), keeping: 1, ended: ended)
                }
                let unknown = unknown(call.name)
                return ToolExecution(result: result(call, .text("Error: " + unknown), failed: .rejected("\(unknown)")))
            }
            let ended = await ending(above: 0)
            return try await start(call, tool, keeping: 0, ended: ended)
        }
        let ended = await ending(above: level + 1)
        let frame = frames[level]
        let running =
            frame.read { token -> RunningCall? in
                token.offered.contains { $0.name == call.name } ? token.running : nil
            } ?? nil
        if let running {
            let event = await running.channel.call(call.name, arguments: call.arguments)
            return try await answer(call, by: event, at: level, ended: ended)
        }
        let link = frame.read { $0.links.first { $0.name == call.name } } ?? nil
        return try await start(call, link!, keeping: level + 1, ended: ended)
    }

    /// A call of a tool, on top of the first `level` pages. It's a page of its own while the call
    /// works with the model, or while the model uses what its result links to.
    private mutating func start(
        _ call: ToolCall, _ tool: AnyTool, keeping level: Int, ended: [ToolPageAddress]
    ) async throws(AgentRuntimeError) -> ToolExecution {
        let origin = Origin(call: call, turn: turn)
        let running: RunningCall
        do {
            running = try tool.call(generatedContent: call.arguments, authority: authority, origin: origin)
        } catch {
            return try await failed(call, error, keeping: level, ended: ended)
        }
        switch await running.answer() {
        case .shown(let page, let offered):
            let links = page.links.map { AnyTool($0) }
            let closed = await open(
                Scope(origin: origin, running: running, offered: offered, links: links), keeping: level)
            return ToolExecution(result: result(call, page.output, ended: ended + closed))
        case .finished(let returned):
            await running.end()
            return await finished(call, returned, keeping: level, ended: ended)
        case .failed(let error), .ended(let error):
            await running.end()
            return try await failed(call, error, keeping: level, ended: ended)
        }
    }

    /// A call the working page at `level` answered.
    private mutating func answer(
        _ call: ToolCall, by event: ScopeAnswer, at level: Int, ended: [ToolPageAddress]
    ) async throws(AgentRuntimeError) -> ToolExecution {
        switch event {
        case .shown(let page, let offered):
            let links = page.links.map { AnyTool($0) }
            frames[level].modify { (token: inout Scope) in
                token.offered = offered
                token.links = links
            }
            return ToolExecution(result: result(call, page.output, ended: ended))
        case .failed(let error):
            // The page goes on as it was; the failure's own page opens on top of it.
            return try await failed(call, error, keeping: level + 1, ended: ended)
        case .finished(let returned):
            let closed = await ending(above: level)
            return await finished(call, returned, keeping: level, ended: ended + closed)
        case .ended(let error):
            let closed = await ending(above: level)
            return try await failed(call, error, keeping: level, ended: ended + closed)
        }
    }

    /// A call's result, on top of the first `level` pages: what it links to is offered on a page
    /// of its own, or the page it landed on is opened.
    private mutating func finished(
        _ call: ToolCall, _ returned: CallReturn, keeping level: Int, ended: [ToolPageAddress]
    ) async -> ToolExecution {
        let landed = await land(returned, from: Origin(call: call, turn: turn), keeping: level)
        return ToolExecution(
            result: result(call, returned.result, landed: landed.address, ended: ended + landed.ended),
            page: landed.page)
    }

    /// What comes after a call's result: its links, on a page of their own; or the page it landed
    /// on, opened now: going back to it when it's already open, or on top. The addresses of the
    /// pages that ended for it.
    private mutating func land(
        _ returned: CallReturn, from origin: Origin, keeping level: Int
    ) async -> (address: ToolPageAddress?, page: ToolPage?, ended: [ToolPageAddress]) {
        // What the call changed, the root offers as it is now.
        register(tools: returned.offered)
        switch returned.next {
        case .links(let links):
            guard !links.isEmpty else { return (nil, nil, []) }
            let ended = await open(
                Scope(origin: origin, running: nil, offered: [], links: links.map { AnyTool($0) }), keeping: level)
            return (nil, nil, ended)
        case .page(let address):
            let page: ToolPage?
            do {
                page = try await pages.open(address)
            } catch {
                page = nil
            }
            let links = (page?.links ?? []).map { AnyTool($0) }
            if let open = frames.firstIndex(where: { $0.read { $0.address } == address }) {
                let ended = await ending(above: open + 1)
                frames[open].modify { (token: inout Scope) in token.links = links }
                return (address, page, ended)
            }
            let ended = await open(
                Scope(origin: origin, address: address, running: nil, offered: [], links: links), keeping: level)
            return (address, page, ended)
        }
    }

    /// A failed call, on top of the first `level` pages: its page, whose links are offered on a
    /// page of their own, like any result's.
    private mutating func failed(_ call: ToolCall, _ error: any Error, keeping level: Int, ended: [ToolPageAddress])
        async throws(AgentRuntimeError) -> ToolExecution
    {
        let failure = try AnyTool.failure(error, toolName: call.name)
        let links = failure.page.links.map { AnyTool($0) }
        var closed: [ToolPageAddress] = []
        if !links.isEmpty {
            closed = await open(
                Scope(origin: Origin(call: call, turn: turn), running: nil, offered: [], links: links),
                keeping: level)
        }
        return ToolExecution(result: result(call, failure.page.output, ended: ended + closed, failed: failure.kind))
    }

    private func result(
        _ call: ToolCall, _ output: ToolOutput, landed: ToolPageAddress? = nil, ended: [ToolPageAddress] = [],
        failed kind: ToolFailureKind? = nil
    ) -> ToolResult {
        ToolResult(
            toolCallID: call.id, name: call.name, output: output, landed: landed, ended: ended, failureKind: kind)
    }
}

/// What one tool call gives the model: the tool's page, or the error it reads when the call
/// failed, so the model can recover instead of the turn ending.
public enum ToolOutcome: Sendable {
    /// What the call did, and what comes next.
    case succeeded(CallReturn)
    /// A failed call: still a page, whose links say how to recover. The kind says why it failed.
    case failed(ToolPage, ToolFailureKind)

    /// What the model reads.
    public var output: ToolOutput {
        switch self {
        case .succeeded(let returned): returned.result
        case .failed(let page, _): page.output
        }
    }
}

extension AnyTool {
    /// Runs the tool, turning its failures into an error the model reads.
    /// Only cancellation escapes.
    public func outcome(
        generatedContent arguments: GeneratedContent,
        authority: any Authority
    ) async throws(AgentRuntimeError) -> ToolOutcome {
        do {
            let returned = try await runOutput(generatedContent: arguments, authority: authority)
            return .succeeded(returned)
        } catch {
            let failure = try Self.failure(error, toolName: name)
            return .failed(failure.page, failure.kind)
        }
    }

    /// A tool's error as the model reads it. Only cancellation escapes.
    static func failure(_ error: any Error, toolName name: String) throws(AgentRuntimeError) -> (
        page: ToolPage, kind: ToolFailureKind
    ) {
        switch error {
        case let error as ToolPageError:
            return (error.page, error.kind)
        case let denial as EffectDenied:
            return (.text("Error: \(denial)"), .rejected(denial.refusal))
        case let error as ToolError:
            return (.text(toolErrorMessage(error, toolName: name)), failureKind(for: error))
        case let mismatch as ArgumentMismatch:
            return (.text("Error: tool \(name) received invalid arguments: \(mismatch)"), .invalidArguments)
        case let error as DecodingError:
            return (
                .text("Error: tool \(name) received invalid arguments: \(decodingMessage(error))"), .invalidArguments
            )
        case is CancellationError:
            throw AgentRuntimeError.cancelled
        default:
            return (.text("Error: \(error)"), .failed)
        }
    }

    private static func toolErrorMessage(_ error: ToolError, toolName: String) -> String {
        switch error {
        case .unauthorized(let reason):
            return "Error: unauthorized: \(reason)"
        case .missingArgument(let key):
            return "Error: tool \(toolName) missing required argument: \(key)"
        case .invalidArgument(let key, let value):
            return "Error: tool \(toolName) invalid argument \(key): \(value)"
        case .notConfigured(let reason):
            return "Error: tool \(toolName) is not configured: \(reason)"
        }
    }

    private static func failureKind(for error: ToolError) -> ToolFailureKind {
        switch error {
        case .missingArgument, .invalidArgument:
            return .invalidArguments
        case .unauthorized(let reason):
            return .rejected(EffectRefusal(reason))
        case .notConfigured:
            return .unavailable
        }
    }

    private static func decodingMessage(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "at \(codingPath(context.codingPath)): missing key '\(key.stringValue)'"
        case .typeMismatch(let type, let context):
            return
                "at \(codingPath(context.codingPath)): expected \(String(describing: type)); \(context.debugDescription)"
        case .valueNotFound(let type, let context):
            return
                "at \(codingPath(context.codingPath)): expected \(String(describing: type)); \(context.debugDescription)"
        case .dataCorrupted(let context):
            return "at \(codingPath(context.codingPath)): \(context.debugDescription)"
        @unknown default:
            return String(describing: error)
        }
    }

    private static func codingPath(_ path: [any CodingKey]) -> String {
        let joined = path.map(\.stringValue).joined(separator: ".")
        return joined.isEmpty ? "<root>" : joined
    }
}

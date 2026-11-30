public import AnyLanguageModel
public import ScopedEffect

public struct ToolExecution: Sendable {
    /// What the call did, as the history keeps it.
    public let result: ToolResult

    public init(result: ToolResult) {
        self.result = result
    }
}

/// What happened while no turn was running: a call that finished, with what it came to; or, when
/// the agent started again, a scope opened again, with its page as it is now, or one that
/// couldn't be, with why.
public struct Arrival: Sendable, Equatable {
    public let call: ToolCall
    public let output: ToolOutput
    public let what: What

    public enum What: Sendable, Equatable {
        case finished
        case openedAgain(ScopeName)
        case ended(ScopeName)
    }

    public init(call: ToolCall, output: ToolOutput, what: What = .finished) {
        self.call = call
        self.output = output
        self.what = what
    }

    /// The arrival as the model reads it.
    public var words: String {
        switch what {
        case .finished: "\(call.name) finished meanwhile: \(output.textRepresentation)"
        case .openedAgain(let name):
            "\(name) was open when you started again, and is open again, as it is now: \(output.textRepresentation)"
        case .ended(let name): "\(name) was open when you started again, and ended: \(output.textRepresentation)"
        }
    }
}

/// The host's tools for one turn.
public struct TurnTools: Sendable {
    /// What the turn starts from: tools that stand alone, and menus, such as a group's.
    public var tools: [any Tool]

    public init(tools: [any Tool] = []) {
        self.tools = tools
    }

    /// Starting from `tools`, and from each of `groups`, offered as its menu.
    public init(tools: [any Tool] = [], groups: [ToolGroup]) {
        self.tools = tools + groups
    }
}

/// The agent's scope: the root its tool calls start from, across its turns, and the scopes of the
/// calls still working.
///
/// A call is a function call. Most return at once, with their result. One that can't return until
/// the model calls one of its tools opens a scope: it shows a page, under a name that says what's
/// open, and offers tools named after it, until it returns, throws, continues as another call, or
/// is cancelled. The scope lasts exactly as long as the call, and the scopes inside it end before
/// it. Scopes sit side by side at the root, and answering ends none of them: a turn is a span of
/// time, and the next turn begins where the last one left off.
public struct AgentSession: ~Copyable, Sendable {
    private var tools: [String: AnyTool] = [:]
    /// The scopes opened from the root, oldest first.
    private var children: [InnerScope] = []
    /// The turn the model is in: the turn each call it makes is opened in.
    private var turn = TurnID()
    /// What happened before the next turn began: scopes opened again, or not, when the agent
    /// started again.
    private var arrived: [Arrival] = []

    /// The authority effect-tools are checked against at dispatch. Defaults
    /// to ``FullAuthority`` (everything open); narrower authorities are
    /// derived per agent/lane, per turn, by the runtime plugin's provider.
    public var authority: any Authority

    public init(authority: any Authority = FullAuthority()) {
        self.authority = authority
    }

    /// The root's tools for this turn, in place of the last turn's: the host's tools can change
    /// between turns.
    public mutating func offer(_ turnTools: TurnTools) {
        tools = [:]
        register(tools: turnTools.tools)
    }

    /// Begins a turn where the last one left off. Each call still working hears the turn, and
    /// offers what it offers now, or finishes: what it came to is returned, as what arrived since
    /// the last turn.
    public mutating func begin(_ turn: TurnID) async -> [Arrival] {
        self.turn = turn
        var arrivals = arrived
        arrived = []
        for entry in entries {
            switch await entry.scope.read({ $0.running })?.channel.enter(turn) {
            case .shown(let page, let offered), .opened(_, let page, let offered):
                entry.scope.modify { (token: inout Scope) in
                    token.page = page
                    token.offered = offered
                }
            case .finished(let returned):
                // What it came to arrives with the turn, and what comes next is offered at its
                // place.
                guard let origin = entry.scope.read({ $0.origin }) else { continue }
                await remove(entry.scope, from: entry.parent)
                register(tools: returned.offered)
                arrivals.append(Arrival(call: origin.call, output: returned.result))
            case .ended:
                await remove(entry.scope, from: entry.parent)
            case .failed, .opening, .passed, nil:
                continue
            }
        }
        return arrivals
    }

    /// Opens again the scopes that were open when the agent stopped, by calling again the calls that
    /// opened them, in order: each child inside the scope it was in. Each one's page as it is now
    /// arrives with the next turn; one that doesn't open again arrives with why, and is among
    /// those returned, ended.
    public mutating func reopen(_ scopes: [(name: ScopeName, call: ToolCall)]) async throws(AgentRuntimeError)
        -> [(name: ScopeName, why: String)]
    {
        var ended: [(name: ScopeName, why: String)] = []
        for (name, call) in scopes {
            let result = try await execute(call).result
            if result.scope?.shown == name, !result.isError {
                arrived.append(Arrival(call: call, output: result.output, what: .openedAgain(name)))
            } else {
                arrived.append(Arrival(call: call, output: result.output, what: .ended(name)))
                ended.append((name, result.output.textRepresentation))
            }
        }
        return ended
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

    /// Cancels every scope still open, as a turn that failed or was cancelled does: their calls
    /// stop, and are waited for. Only the root is left.
    public mutating func end() async {
        let open = children
        children = []
        for scope in open.reversed() {
            if let token = scope.take() { await token.end() }
        }
    }

    /// The scope a call opens under: the root, or an open scope.
    private enum Parent {
        case root
        case scope(InnerScope)
    }

    /// Every open scope with the scope it's under, oldest first, each before the scopes inside it:
    /// the order the model sees their tools in, after the root's.
    private var entries: [(scope: InnerScope, parent: Parent)] {
        func walk(_ scopes: [InnerScope], under parent: Parent) -> [(scope: InnerScope, parent: Parent)] {
            scopes.flatMap { scope in
                [(scope, parent)] + walk(scope.read { $0.children } ?? [], under: .scope(scope))
            }
        }
        return walk(children, under: .root)
    }

    /// The tools the model can call now: the root's, in a stable order, then each open scope's,
    /// oldest first. Opening or ending a scope changes only the end of the list.
    public func allTools() -> [AnyTool] {
        var seen: Set<String> = []
        let root = tools.values.sorted { $0.name < $1.name }
        let open = entries.flatMap { $0.scope.read { $0.tools } ?? [] }
        return (root + open).filter { seen.insert($0.name).inserted }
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

    private func children(of parent: Parent) -> [InnerScope] {
        switch parent {
        case .root: children
        case .scope(let scope): scope.read { $0.children } ?? []
        }
    }

    private mutating func setChildren(_ scopes: [InnerScope], of parent: Parent) {
        switch parent {
        case .root: children = scopes
        case .scope(let scope): scope.modify { (token: inout Scope) in token.children = scopes }
        }
    }

    /// Opens `token` under `parent`, beside the scopes already there.
    private mutating func open(_ token: consuming Scope, under parent: Parent) {
        setChildren(children(of: parent) + [InnerScope(token)], of: parent)
    }

    /// Removes `scope` from under `parent`, ending it, and the scopes inside it first.
    private mutating func remove(_ scope: InnerScope, from parent: Parent) async {
        setChildren(children(of: parent).filter { $0 !== scope }, of: parent)
        if let token = scope.take() { await token.end() }
    }

    /// The names of `scope` and of every scope inside it.
    private func names(in scope: InnerScope) -> [ScopeName] {
        let (name, inside) = scope.read { ($0.name, $0.children) } ?? (nil, [])
        return (name.map { [$0] } ?? []) + inside.flatMap { names(in: $0) }
    }

    /// Runs one call: a root tool's in a scope of its own, or a scope's tool in that scope.
    public mutating func execute(_ call: ToolCall) async throws(AgentRuntimeError) -> ToolExecution {
        if let tool = tools[call.name] {
            return try await start(call, tool, with: call.arguments, under: .root)
        }
        if let owner = entries.first(where: { $0.scope.read { $0.cancels(call.name) } ?? false }) {
            return try await cancel(call, owner.scope, under: owner.parent)
        }
        for entry in entries {
            guard let own = entry.scope.read({ $0.own(call.name) }) ?? nil,
                let running = entry.scope.read({ $0.running })
            else { continue }
            let event = await running.channel.call(own, arguments: call.arguments)
            return try await answer(call, by: event, in: entry.scope, under: entry.parent)
        }
        let unknown = unknown(call.name)
        return ToolExecution(result: result(call, .text("Error: " + unknown), failed: .rejected("\(unknown)")))
    }

    /// A call of `tool`, with `arguments`, under `parent`: it returns at once, or opens a scope of
    /// its own there, as the name it shows. One already open as that name is shown instead.
    private mutating func start(
        _ call: ToolCall, _ tool: AnyTool, with arguments: GeneratedContent, under parent: Parent,
        ending: [ScopeName] = []
    ) async throws(AgentRuntimeError) -> ToolExecution {
        let origin = Origin(call: call, turn: turn)
        let running: RunningCall
        do {
            running = try tool.call(generatedContent: arguments, authority: authority, origin: origin)
        } catch {
            return try failed(call, error, ending: ending)
        }
        switch await running.answer() {
        case .opened(let name, let page, let offered):
            if let open = entries.first(where: { $0.scope.read { $0.name } == name }) {
                await running.end()
                let (page, tools) = open.scope.read { ($0.page, $0.tools) } ?? (page, [])
                return shown(call, page, as: name, offering: tools, ending: ending)
            }
            let scope = Scope(origin: origin, name: name, page: page, running: running, offered: offered)
            let tools = scope.tools
            open(scope, under: parent)
            return shown(call, page, as: name, offering: tools, ending: ending)
        case .shown(let page, let offered):
            // A page shown before the scope was named: named after its tool.
            let name = ScopeName(tool.name)
            let scope = Scope(origin: origin, name: name, page: page, running: running, offered: offered)
            let tools = scope.tools
            open(scope, under: parent)
            return shown(call, page, as: name, offering: tools, ending: ending)
        case .finished(let returned):
            await running.end()
            return try await finished(call, returned, under: parent, ending: ending)
        case .failed(let error), .ended(let error):
            await running.end()
            return try failed(call, error, ending: ending)
        case .opening, .passed:
            // Nothing was called in it yet, to answer.
            await running.end()
            return try failed(call, ScopeCallUnanswered(), ending: ending)
        }
    }

    /// A call the open scope `scope`, under `parent`, answered.
    private mutating func answer(
        _ call: ToolCall, by event: ScopeAnswer, in scope: InnerScope, under parent: Parent
    ) async throws(AgentRuntimeError) -> ToolExecution {
        switch event {
        case .shown(let page, let offered), .opened(_, let page, let offered):
            let updated: (name: ScopeName, tools: [AnyTool])? = scope.modify { (token: inout Scope) in
                token.page = page
                token.offered = offered
                return (token.name, token.tools)
            }
            let (name, tools) = updated ?? (ScopeName(call.name), [])
            return shown(call, page, as: name, offering: tools)
        case .failed(let error):
            // The scope goes on as it was.
            return try failed(call, error)
        case .passed:
            return try failed(call, ScopeCallUnanswered())
        case .opening(let tool, let arguments):
            // A call made inside it: a scope it opens is its child.
            return try await start(call, tool, with: arguments, under: .scope(scope))
        case .finished(let returned):
            let ending = names(in: scope)
            await remove(scope, from: parent)
            let execution = try await finished(call, returned, under: parent, ending: ending)
            return try await told(parent, call, ending, execution)
        case .ended(let error):
            let ending = names(in: scope)
            await remove(scope, from: parent)
            return try await told(parent, call, ending, try failed(call, error, ending: ending))
        }
    }

    /// `ending`, which was inside `parent`, ended as `execution` says: the scope it was in hears
    /// it, and what that scope shows now, or how it ends in turn, joins the answer.
    private mutating func told(
        _ parent: Parent, _ call: ToolCall, _ ending: [ScopeName], _ execution: ToolExecution
    ) async throws(AgentRuntimeError) -> ToolExecution {
        guard case .scope(let scope) = parent, let name = ending.first,
            let running = scope.read({ $0.running })
        else { return execution }
        let above = entries.first { $0.scope === scope }?.parent ?? .root
        switch await running.channel.childEnded(name, result: execution.result.output) {
        case .shown(let page, let offered), .opened(_, let page, let offered):
            let updated: (name: ScopeName, tools: [AnyTool])? = scope.modify { (token: inout Scope) in
                token.page = page
                token.offered = offered
                return (token.name, token.tools)
            }
            guard let updated else { return execution }
            return joined(execution, shown(call, page, as: updated.name, offering: updated.tools))
        case .finished(let returned):
            let closing = names(in: scope)
            await remove(scope, from: above)
            let after = try await finished(call, returned, under: above, ending: closing)
            return joined(execution, try await told(above, call, closing, after))
        case .ended(let error):
            let closing = names(in: scope)
            await remove(scope, from: above)
            return joined(execution, try await told(above, call, closing, try failed(call, error, ending: closing)))
        case .failed, .passed, .opening:
            return execution
        }
    }

    /// One call's answer, then what it led to: read one after the other, every scope either ended
    /// ended, and the page shown last, shown.
    private func joined(_ first: ToolExecution, _ then: ToolExecution) -> ToolExecution {
        let output = ToolOutput.text(
            [first.result.output.textRepresentation, then.result.output.textRepresentation]
                .filter { !$0.isEmpty }.joined(separator: "\n\n"))
        let mark = ScopeMark(
            shown: then.result.scope?.shown ?? first.result.scope?.shown,
            ended: (first.result.scope?.ended ?? []) + (then.result.scope?.ended ?? []))
        return ToolExecution(
            result: result(
                call(of: first.result), output, scope: mark,
                failed: first.result.failureKind ?? then.result.failureKind))
    }

    /// The call a result answers, as far as a result says.
    private func call(of result: ToolResult) -> ToolCall {
        ToolCall(id: result.toolCallID, name: result.name, arguments: GeneratedContent(properties: [:]))
    }

    /// The model ends `scope` without finishing it: it's cancelled, and the scopes inside it first.
    /// The scope it was in hears it.
    private mutating func cancel(_ call: ToolCall, _ scope: InnerScope, under parent: Parent)
        async throws(AgentRuntimeError) -> ToolExecution
    {
        let ending = names(in: scope)
        let name = scope.read { $0.name }
        await remove(scope, from: parent)
        let said = name.map { "Ended \($0) without finishing it." } ?? "Ended."
        let execution = ToolExecution(result: result(call, .text(said), scope: ScopeMark(ended: ending)))
        return try await told(parent, call, ending, execution)
    }

    /// A call's result, under `parent`: what it did, or what the call it continues as does, made
    /// at its place.
    private mutating func finished(
        _ call: ToolCall, _ returned: CallReturn, under parent: Parent, ending: [ScopeName] = []
    ) async throws(AgentRuntimeError) -> ToolExecution {
        // What the call changed, the root offers as it is now.
        register(tools: returned.offered)
        if let continuation = returned.continuation {
            return try await start(call, continuation.tool, with: continuation.arguments, under: parent, ending: ending)
        }
        return ToolExecution(
            result: result(call, returned.result, scope: ending.isEmpty ? nil : ScopeMark(ended: ending)))
    }

    /// A scope's page as the call's result: what it shows, then each tool it offers, with what
    /// it's for. The history keeps it as the model read it.
    private func shown(
        _ call: ToolCall, _ page: ToolPage, as name: ScopeName, offering tools: [AnyTool], ending: [ScopeName] = []
    ) -> ToolExecution {
        let mark = ScopeMark(shown: name, ended: ending)
        guard case .text(let text) = page.output else {
            return ToolExecution(result: result(call, page.output, scope: mark))
        }
        let affordances = tools.map { tool in
            let description = tool.description.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return description.isEmpty ? "- `\(tool.name)`" : "- `\(tool.name)`: \(description)"
        }
        let reading = text + (affordances.isEmpty ? "" : "\n\nNow you can use:\n" + affordances.joined(separator: "\n"))
        return ToolExecution(result: result(call, .text(reading), scope: mark))
    }

    /// A failed call: what went wrong, as its result.
    private func failed(_ call: ToolCall, _ error: any Error, ending: [ScopeName] = []) throws(AgentRuntimeError)
        -> ToolExecution
    {
        let failure = try AnyTool.failure(error, toolName: call.name)
        return ToolExecution(
            result: result(
                call, failure.page.output, scope: ending.isEmpty ? nil : ScopeMark(ended: ending),
                failed: failure.kind))
    }

    private func result(
        _ call: ToolCall, _ output: ToolOutput, scope: ScopeMark? = nil, failed kind: ToolFailureKind? = nil
    ) -> ToolResult {
        ToolResult(toolCallID: call.id, name: call.name, output: output, scope: scope, failureKind: kind)
    }
}

/// What one tool call gives the model: the tool's page, or the error it reads when the call
/// failed, so the model can recover instead of the turn ending.
public enum ToolOutcome: Sendable {
    /// What the call did, and what comes next.
    case succeeded(CallReturn)
    /// A failed call: what went wrong, as the model reads it. The kind says why it failed.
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

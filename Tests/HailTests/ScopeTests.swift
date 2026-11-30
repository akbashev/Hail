import AnyLanguageModel
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import Synchronization
import Testing

/// A call is a function call: most return at once; one that needs the model again opens a scope,
/// named for what's open, offering tools named after it, until it returns, continues as another
/// call, or is cancelled.
@Suite("Scopes")
struct ScopeTests {
    /// A change to `subject`, open until it's saved: saving `ok` returns, anything else is what's
    /// wrong, and the change stays open.
    struct Change: HailCore.Tool {
        @Generable struct Input: Sendable { let subject: String }
        @Generable struct Text: Sendable { let text: String }
        enum Call: Sendable { case save(String) }

        let cancelled: Flag?

        init(cancelled: Flag? = nil) {
            self.cancelled = cancelled
        }

        var name: String { "change" }
        var description: String { "Changes something." }

        func effect(for input: Input) throws -> ClockEffect { ClockEffect() }

        func run(_ input: Input, in scope: borrowing ToolScope<Call>, token: borrowing EffectToken<ClockEffect>)
            async throws -> CallReturn
        {
            let options = [
                ScopeOption<Call>(name: "save", description: "Saves it.", input: Text.self) { .save($0.text) }
            ]
            await scope.show(.text("changing \(input.subject)"), as: ScopeName(input.subject), offering: options)
            while let event = await scope.next() {
                switch consume event {
                case .call(let call):
                    let value = call.value
                    switch value {
                    case .save(let text) where text == "ok":
                        return .text("saved \(input.subject)")
                    case .save(let text):
                        await call.reply(.text("not saved: \(text)"), offering: options)
                    }
                case .turn(let turn):
                    await turn.show(.text("changing \(input.subject), again"), offering: options)
                case .childEnded(let child):
                    await child.pass()
                }
            }
            cancelled?.raise()
            throw CancellationError()
        }
    }

    /// Whether something happened, as a test asks it afterwards.
    final class Flag: Sendable {
        private let raised = Mutex(false)
        func raise() { raised.withLock { $0 = true } }
        var isRaised: Bool { raised.withLock { $0 } }
    }

    /// A tool that returns at once.
    struct Reading: HailCore.Tool {
        typealias Input = EmptyToolInput
        var name: String { "read" }
        var description: String { "Reads something." }

        func effect(for input: EmptyToolInput) throws -> ClockEffect { ClockEffect() }

        func run(
            _ input: EmptyToolInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>
        ) async throws -> CallReturn {
            .text("read")
        }
    }

    private func call(_ session: inout AgentSession, _ id: String, _ name: String, _ argument: (String, String)? = nil)
        async throws -> ToolResult
    {
        let arguments =
            argument.map { GeneratedContent(properties: [$0.0: GeneratedContent($0.1)]) }
            ?? GeneratedContent(properties: [:])
        return try await session.execute(ToolCall(id: id, name: name, arguments: arguments)).result
    }

    private func session(_ tools: [any HailCore.Tool] = [Change(), Reading()]) -> AgentSession {
        var session = AgentSession()
        session.offer(TurnTools(tools: tools))
        return session
    }

    @Test("a call that returns at once opens nothing")
    func returningOpensNothing() async throws {
        var session = session()
        let read = try await call(&session, "1", "read")
        #expect(read.output == .text("read"))
        #expect(read.scope == nil)
        #expect(session.schemas().map(\.name) == ["change", "read"])
    }

    @Test(
        "a call that opens a scope shows its page with what it offers, named after it, after the root's tools"
    )
    func openingShowsThePage() async throws {
        var session = session()
        let opened = try await call(&session, "1", "change", ("subject", "a"))

        #expect(opened.scope == ScopeMark(shown: ScopeName("a")))
        #expect(
            opened.output
                == .text(
                    "changing a\n\nNow you can use:\n- `a_save`: Saves it.\n- `a_cancel`: Ends a without finishing it."
                ))
        #expect(session.schemas().map(\.name) == ["change", "read", "a_save", "a_cancel"])
    }

    @Test("a tool that doesn't finish answers, and the scope stays open; one that does ends it, and its tools go")
    func savingEndsTheScope() async throws {
        var session = session()
        _ = try await call(&session, "1", "change", ("subject", "a"))

        let notSaved = try await call(&session, "2", "a_save", ("text", "wrong"))
        #expect(notSaved.output.textRepresentation.hasPrefix("not saved: wrong"))
        #expect(notSaved.scope == ScopeMark(shown: ScopeName("a")))
        #expect(session.schemas().map(\.name) == ["change", "read", "a_save", "a_cancel"])

        let saved = try await call(&session, "3", "a_save", ("text", "ok"))
        #expect(saved.output == .text("saved a"))
        #expect(saved.scope == ScopeMark(ended: [ScopeName("a")]))
        #expect(session.schemas().map(\.name) == ["change", "read"])
    }

    @Test("two scopes sit side by side, each offering its own tools under its own name")
    func scopesSideBySide() async throws {
        var session = session()
        _ = try await call(&session, "1", "change", ("subject", "a"))
        _ = try await call(&session, "2", "read")
        _ = try await call(&session, "3", "change", ("subject", "b"))
        #expect(
            session.schemas().map(\.name) == ["change", "read", "a_save", "a_cancel", "b_save", "b_cancel"])

        #expect(try await call(&session, "4", "b_save", ("text", "ok")).output == .text("saved b"))
        #expect(try await call(&session, "5", "a_save", ("text", "ok")).output == .text("saved a"))
    }

    @Test("a call that would open a scope already open shows that one, and no second opens")
    func oneScopePerName() async throws {
        var session = session()
        _ = try await call(&session, "1", "change", ("subject", "a"))
        _ = try await call(&session, "2", "a_save", ("text", "wrong"))
        let again = try await call(&session, "3", "change", ("subject", "a"))

        #expect(again.output.textRepresentation.hasPrefix("not saved: wrong"))
        #expect(session.schemas().map(\.name) == ["change", "read", "a_save", "a_cancel"])
    }

    @Test("cancelling ends the scope without finishing it: its call stops, and its tools go")
    func cancellingEndsTheScope() async throws {
        let cancelled = Flag()
        var session = session([Change(cancelled: cancelled)])
        _ = try await call(&session, "1", "change", ("subject", "a"))

        let ended = try await call(&session, "2", "a_cancel")
        #expect(ended.output == .text("Ended a without finishing it."))
        #expect(ended.scope == ScopeMark(ended: [ScopeName("a")]))
        #expect(session.schemas().map(\.name) == ["change"])
        #expect(cancelled.isRaised)
    }

    @Test("a scope stays open across turns, showing where it is at each")
    func scopesStayOpenAcrossTurns() async throws {
        var session = session()
        _ = try await call(&session, "1", "change", ("subject", "a"))
        let arrivals = await session.begin(TurnID())

        #expect(arrivals.isEmpty)
        #expect(session.schemas().map(\.name) == ["change", "read", "a_save", "a_cancel"])
        #expect(try await call(&session, "2", "a_save", ("text", "ok")).output == .text("saved a"))
    }

    @Test(
        "a group is a menu: the root offers it in a sentence; opening it shows the rest and its tools; choosing one is that call, made in its place"
    )
    func aGroupIsAMenu() async throws {
        var session = AgentSession()
        session.offer(
            TurnTools(
                tools: [Reading()],
                groups: [
                    ToolGroup(
                        name: "counter", description: "Counts cups. Add one for each cup.",
                        tools: [Named(name: "counter_add"), Named(name: "counter_reset")])
                ]))
        #expect(session.schemas().map(\.name) == ["counter", "read"])
        #expect(session.tool(named: "counter")?.description == "Counts cups.")

        let opened = try await call(&session, "1", "counter")
        #expect(opened.output.textRepresentation.hasPrefix("Counts cups. Add one for each cup."))
        #expect(opened.output.textRepresentation.contains("- `counter_add`: counter_add on the counter"))
        #expect(
            session.schemas().map(\.name) == ["counter", "read", "counter_add", "counter_reset", "counter_cancel"])

        let added = try await call(&session, "2", "counter_add")
        #expect(added.output == .text("did counter_add"))
        #expect(added.scope == ScopeMark(ended: [ScopeName("counter")]))
        #expect(session.schemas().map(\.name) == ["counter", "read"])
    }

    /// A tool that says it ran.
    struct Named: HailCore.Tool {
        typealias Input = EmptyToolInput
        let name: String
        var description: String { "\(name) on the counter" }

        func effect(for input: EmptyToolInput) throws -> ClockEffect { ClockEffect() }

        func run(
            _ input: EmptyToolInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>
        ) async throws -> CallReturn {
            .text("did \(name)")
        }
    }

    /// A plan that needs a change made first: asking for it opens the change inside the plan,
    /// and the plan hears what it came to.
    struct Plan: HailCore.Tool {
        typealias Input = EmptyToolInput
        enum Call: Sendable { case needs, done }

        var name: String { "plan" }
        var description: String { "Plans something." }

        func effect(for input: EmptyToolInput) throws -> ClockEffect { ClockEffect() }

        func run(
            _ input: EmptyToolInput, in scope: borrowing ToolScope<Call>, token: borrowing EffectToken<ClockEffect>
        )
            async throws -> CallReturn
        {
            let options = [
                ScopeOption<Call>(name: "needs_a", description: "Changes a first.", input: EmptyToolInput.self) {
                    _ in .needs
                },
                ScopeOption<Call>(name: "done", description: "Finishes the plan.", input: EmptyToolInput.self) {
                    _ in .done
                },
            ]
            await scope.show(.text("planning"), as: ScopeName("plan"), offering: options)
            while let event = await scope.next() {
                switch consume event {
                case .call(let call):
                    let value = call.value
                    switch value {
                    case .needs: await call.open(Change(), with: GeneratedContent(properties: ["subject": "a"]))
                    case .done: return .text("planned")
                    }
                case .turn(let turn):
                    await turn.show(.text("planning"), offering: options)
                case .childEnded(let child):
                    let said = "planning, with \(child.name): \(child.result.textRepresentation)"
                    await child.show(.text(said), offering: options)
                }
            }
            throw CancellationError()
        }
    }

    @Test("a scope's tool can open a scope inside it: the plan hears what that came to when it ends")
    func childScopes() async throws {
        var session = session([Plan()])
        _ = try await call(&session, "1", "plan")
        let child = try await call(&session, "2", "plan_needs_a")

        #expect(child.scope == ScopeMark(shown: ScopeName("a")))
        #expect(
            session.schemas().map(\.name) == ["plan", "plan_needs_a", "plan_done", "plan_cancel", "a_save", "a_cancel"])

        let saved = try await call(&session, "3", "a_save", ("text", "ok"))
        #expect(saved.output.textRepresentation.hasPrefix("saved a\n\nplanning, with a: saved a"))
        #expect(saved.scope == ScopeMark(shown: ScopeName("plan"), ended: [ScopeName("a")]))
        #expect(session.schemas().map(\.name) == ["plan", "plan_needs_a", "plan_done", "plan_cancel"])
    }

    @Test("a scope that ends ends the scopes inside it first: what they did stays done")
    func endingAParentEndsItsChildren() async throws {
        var session = session([Plan()])
        _ = try await call(&session, "1", "plan")
        _ = try await call(&session, "2", "plan_needs_a")

        let ended = try await call(&session, "3", "plan_cancel")
        #expect(ended.scope == ScopeMark(ended: [ScopeName("plan"), ScopeName("a")]))
        #expect(session.schemas().map(\.name) == ["plan"])
    }

    @Test(
        "when the agent starts again, the scopes that were open open again, by their calls, each child inside its scope"
    )
    func scopesOpenAgain() async throws {
        let plan = ToolCall(id: "1", name: "plan", arguments: GeneratedContent(properties: [:]))
        let needs = ToolCall(id: "2", name: "plan_needs_a", arguments: GeneratedContent(properties: [:]))
        let other = ToolCall(id: "3", name: "change", arguments: GeneratedContent(properties: ["subject": "b"]))
        var session = session([Plan()])

        let ended = try await session.reopen([
            (ScopeName("plan"), plan), (ScopeName("a"), needs), (ScopeName("b"), other),
        ])

        // `change` isn't offered any more: b couldn't open again, and is ended.
        #expect(ended.map(\.name) == [ScopeName("b")])
        #expect(
            session.schemas().map(\.name) == ["plan", "plan_needs_a", "plan_done", "plan_cancel", "a_save", "a_cancel"])
        let arrivals = await session.begin(TurnID())
        #expect(
            arrivals.map(\.what) == [
                .openedAgain(ScopeName("plan")), .openedAgain(ScopeName("a")), .ended(ScopeName("b")),
            ])
        #expect(
            arrivals[1].words.hasPrefix(
                "a was open when you started again, and is open again, as it is now: changing a"))
    }

    @Test("the history says which scopes are still open, with the call that opened each, in order")
    func historyKnowsTheOpenScopes() throws {
        func call(_ id: String, _ name: String) -> ToolCall {
            ToolCall(id: id, name: name, arguments: GeneratedContent(properties: [:]))
        }
        func step(_ id: String, _ name: String, _ mark: ScopeMark) -> [AgentHistory.Event] {
            [
                .called(call(id, name), at: Date()),
                .resulted(ToolResult(toolCallID: id, name: name, output: .text(""), scope: mark), at: Date()),
            ]
        }
        let events: [AgentHistory.Event] =
            [.received(AgentHistory.Input(content: GeneratedContent("go"), at: Date()), turn: TurnID())]
            + step("1", "plan", ScopeMark(shown: ScopeName("plan")))
            + step("2", "plan_needs_a", ScopeMark(shown: ScopeName("a")))
            + step("3", "a_save", ScopeMark(shown: ScopeName("a")))
            + step("4", "change", ScopeMark(shown: ScopeName("b")))
            + step("5", "b_save", ScopeMark(ended: [ScopeName("b")]))
        let history = try events.reduce(AgentHistory()) { try $0.applying($1) }

        #expect(history.openScopes.map(\.name) == [ScopeName("plan"), ScopeName("a")])
        #expect(history.openScopes.map(\.call.name) == ["plan", "plan_needs_a"])
    }
}

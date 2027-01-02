import AnyLanguageModel
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import Synchronization
import Testing

/// Pages are calls: a page a call lands on opens on top of those open, and stays open while its
/// turn goes on, whatever else is called; the model closes one by name, and a turn's end closes
/// them all.
@Suite("Pages as calls")
struct PageStackTests {
    /// What each page shows now, and the tools it offers: none for a page that's gone.
    final class Places: Sendable {
        let state = Mutex<[String: (text: String, tools: [OfferedTool])]>([
            "code": ("code: 1", [OfferedTool(name: "save", landing: "object"), OfferedTool(name: "explain")]),
            "object": ("object: 0", [OfferedTool(name: "log"), OfferedTool(name: "back", landing: "code")]),
            "counter": ("counter: 0", [OfferedTool(name: "add", landing: "counter")]),
        ])

        subscript(address: String) -> (text: String, tools: [OfferedTool])? {
            get { state.withLock { $0[address] } }
            set { state.withLock { $0[address] = newValue } }
        }
    }

    struct PlacePages: ToolPages {
        let places: Places

        func open(_ address: ToolPageAddress) async throws(ToolPageUnavailable) -> ToolPage {
            guard let place = places[address.rawValue] else { throw .gone }
            return ToolPage(.text(place.text), links: place.tools)
        }
    }

    /// A tool that does what it's called, and lands on `landing`, if it has one.
    struct OfferedTool: HailCore.Tool {
        let name: String
        var landing: String?
        var description: String { "\(name) it" }

        func effect(for input: EmptyToolInput) throws -> ClockEffect { ClockEffect() }

        func run(
            _ input: EmptyToolInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>
        ) async throws
            -> CallReturn
        {
            guard let landing else { return .text("did \(name)") }
            return .text("did \(name)", landing: ToolPageAddress(rawValue: landing))
        }
    }

    private func call(_ session: inout AgentSession, _ id: String, _ name: String) async throws -> ToolExecution {
        try await session.execute(ToolCall(id: id, name: name, arguments: GeneratedContent(properties: [:])))
    }

    private func session(_ places: Places) -> AgentSession {
        var session = AgentSession()
        session.offer(
            TurnTools(
                tools: [
                    OfferedTool(name: "edit", landing: "code"), OfferedTool(name: "count", landing: "counter"),
                    OfferedTool(name: "read"),
                ],
                pages: PlacePages(places: places)))
        return session
    }

    private func address(_ name: String) -> ToolPageAddress { ToolPageAddress(rawValue: name) }

    @Test(
        "a group is a page: the turn starts from its link, which says what it's for in a sentence; going there shows the rest and its tools"
    )
    func aGroupIsAPage() async throws {
        var session = AgentSession()
        session.offer(
            TurnTools(
                tools: [OfferedTool(name: "alone")],
                groups: [
                    ToolGroup(
                        name: "counter", description: "Counts cups. Add one for each cup.",
                        tools: [OfferedTool(name: "counter_add"), OfferedTool(name: "counter_reset")])
                ]))
        #expect(session.schemas().map(\.name).sorted() == ["alone", "counter"])
        #expect(session.tool(named: "counter")?.description == "Counts cups.")
        let opened = try await call(&session, "1", "counter")
        #expect(opened.result.landed == address("counter"))
        let reading = opened.page.map { ToolAnswer(result: opened.result, page: $0, tools: []).reading }
        #expect(reading?.contains("Counts cups. Add one for each cup.") == true)
        #expect(reading?.contains("Now you can use:\n- `counter_add`: counter_add it") == true)
        #expect(Set(session.schemas().map(\.name)).isSuperset(of: ["counter_add", "counter_reset"]))
    }

    @Test(
        "a tool of a group is called by name without going to its page first: its page opens, and it's called there; a name no one has is still no tool"
    )
    func aToolNotShownIsCalledOnItsPage() async throws {
        var session = AgentSession()
        session.offer(
            TurnTools(
                tools: [OfferedTool(name: "alone")],
                groups: [
                    ToolGroup(
                        name: "counter", description: "Counts cups. Add one for each cup.",
                        tools: [OfferedTool(name: "counter_add"), OfferedTool(name: "counter_reset")])
                ]))
        // It isn't shown: only the group's link is.
        #expect(session.schemas().map(\.name).sorted() == ["alone", "counter"])
        let added = try await call(&session, "1", "counter_add")
        #expect(added.result.output.textRepresentation == "did counter_add")
        #expect(added.result.failureKind == nil)
        // Its page is open now, so the rest of the group is shown.
        #expect(Set(session.schemas().map(\.name)).isSuperset(of: ["counter_add", "counter_reset"]))

        let missing = try await call(&session, "2", "counter_multiply")
        #expect(missing.result.failureKind != nil)
        #expect(missing.result.output.textRepresentation.contains("There's no tool `counter_multiply`"))
    }

    @Test("a call that lands on a page keeps what it did and the address, and shows the page now")
    func landingKeepsTheAddress() async throws {
        var session = session(Places())
        let opened = try await call(&session, "1", "edit")

        #expect(opened.result.output == .text("did edit"))
        #expect(opened.result.landed == address("code"))
        #expect(opened.page?.output == .text("code: 1"))
        #expect(session.schemas().map(\.name) == ["save", "explain", "count", "edit", "read", "close_page"])
    }

    @Test("a page's tool that lands on its own page stays there, with the page's tools as they are now")
    func landingOnItsOwnPageStays() async throws {
        let places = Places()
        var session = session(places)
        _ = try await call(&session, "1", "count")
        places["counter"] = ("counter: 1", [OfferedTool(name: "add", landing: "counter"), OfferedTool(name: "reset")])
        let added = try await call(&session, "2", "add")

        #expect(added.page?.output == .text("counter: 1"))
        #expect(added.result.ended.isEmpty)
        #expect(session.schemas().map(\.name) == ["add", "reset", "count", "edit", "read", "close_page"])
    }

    @Test("a page a page's tool lands on opens on top of it: its tools first, then those below")
    func pagesStack() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")
        let saved = try await call(&session, "2", "save")

        #expect(saved.result.landed == address("object"))
        #expect(
            session.schemas().map(\.name) == ["log", "back", "save", "explain", "count", "edit", "read", "close_page"])
        #expect(try await call(&session, "3", "log").result.ended.isEmpty)
    }

    @Test("calling a tool of a page further down ends nothing: the pages above it stay open")
    func callingBelowKeepsAbove() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")
        _ = try await call(&session, "2", "save")

        let explained = try await call(&session, "3", "explain")
        #expect(explained.result.ended.isEmpty)
        #expect(
            session.schemas().map(\.name) == ["log", "back", "save", "explain", "count", "edit", "read", "close_page"])
    }

    @Test("calling a root tool ends nothing: what it opens goes on top, and the page left can be gone back to")
    func rootToolsKeepEveryPage() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")

        let read = try await call(&session, "2", "read")
        #expect(read.result.ended.isEmpty)
        let counted = try await call(&session, "3", "count")
        #expect(counted.result.ended.isEmpty)
        #expect(session.schemas().map(\.name) == ["add", "save", "explain", "count", "edit", "read", "close_page"])
        // The code page is still there to use.
        #expect(try await call(&session, "4", "explain").result.failureKind == nil)
    }

    @Test("landing on a page already open brings it back to the top, as it is now: nothing ends")
    func landingGoesBack() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")
        _ = try await call(&session, "2", "save")

        let back = try await call(&session, "3", "back")
        #expect(back.result.landed == address("code"))
        #expect(back.result.ended.isEmpty)
        #expect(
            session.schemas().map(\.name) == ["save", "explain", "log", "back", "count", "edit", "read", "close_page"])
    }

    @Test("the model closes a page by its address: its tools leave, and the result says it ended")
    func closingAPage() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")
        _ = try await call(&session, "2", "save")

        let closed = try await session.execute(
            ToolCall(id: "3", name: "close_page", arguments: GeneratedContent(properties: ["page": "code"])))
        #expect(closed.result.ended == [address("code")])
        #expect(closed.result.output == .text("Closed `code`."))
        #expect(session.schemas().map(\.name) == ["log", "back", "count", "edit", "read", "close_page"])

        // One that isn't open is refused, naming those that are.
        let missing = try await session.execute(
            ToolCall(id: "4", name: "close_page", arguments: GeneratedContent(properties: ["page": "code"])))
        #expect(missing.result.failureKind != nil)
        #expect(missing.result.output.textRepresentation.contains("Open: `object`"))

        // With none left to close, the tool isn't offered.
        _ = try await session.execute(
            ToolCall(id: "5", name: "close_page", arguments: GeneratedContent(properties: ["page": "object"])))
        #expect(session.schemas().map(\.name) == ["count", "edit", "read"])
    }

    @Test("a turn's end closes every page: the next turn starts from the root")
    func aTurnsEndClosesItsPages() async throws {
        var session = session(Places())
        _ = try await call(&session, "1", "edit")
        _ = try await call(&session, "2", "save")

        #expect(await session.closePages() == [address("code"), address("object")])
        #expect(await session.begin(TurnID()).isEmpty)
        #expect(session.schemas().map(\.name) == ["count", "edit", "read"])
    }

    @Test("the history says which pages its open turn has open; a turn that closed has none; started again mid-turn, the agent is back on them")
    func historyKnowsThePages() async throws {
        var session = session(Places())
        var events: [AgentHistory.Event] = [
            .received(AgentHistory.Input(content: try Content("go"), at: Date()), turn: TurnID())
        ]
        for (id, name) in [("1", "edit"), ("2", "save"), ("3", "explain")] {
            let execution = try await call(&session, id, name)
            events += [
                .called(ToolCall(id: id, name: name, arguments: GeneratedContent(properties: [:])), at: Date()),
                .resulted(execution.result, at: Date()),
            ]
        }
        let history = try events.reduce(AgentHistory()) { try $0.applying($1) }
        #expect(history.openPages == [address("code"), address("object")])

        var started = self.session(Places())
        await started.restore(history.openPages)
        #expect(started.schemas().map(\.name) == session.schemas().map(\.name))

        // Answered, the turn is closed, and its pages with it.
        let closed = try history.applying(.replied(.init(content: try Content("on it"), at: Date())))
        #expect(closed.openPages.isEmpty)
    }

    @Test("started again, a page that's gone isn't opened; the others are")
    func restoringSkipsAGonePage() async throws {
        let places = Places()
        places["code"] = nil
        var session = session(places)
        await session.restore([address("code"), address("object")])
        #expect(session.schemas().map(\.name) == ["log", "back", "count", "edit", "read", "close_page"])
    }
}

import AnyLanguageModel
import DistributedCluster
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import Synchronization
import Testing

@testable import HailAgentRuntime

/// An answer that leaves work in the turn unfinished, as the host's pages say, isn't given: the
/// model is told what isn't done, in the journal, and answers again. Once a turn: the second answer
/// is given whatever it says.
@Suite("Unfinished work")
struct UnfinishedWorkTests {
    let agentID = AgentID(role: Role("tester"), contextID: AgentContextID("unfinished"))

    @Test("an answer over unfinished work is asked again once, with what isn't done")
    func anAnswerOverUnfinishedWorkIsAskedAgain() async throws {
        let (steps, asked) = try await run(unfinished: ["bob isn't made yet: its code doesn't build."])
        #expect(steps == ["received", "noticed bob isn't made yet: its code doesn't build.", "replied Bob isn't made yet."])
        #expect(asked.count == 2)
        guard case .prompt(let prompt)? = asked.last?.last else {
            Issue.record("The second request doesn't end with the notice")
            return
        }
        // Only what isn't done, as the tools said it.
        #expect(prompt.asText == "bob isn't made yet: its code doesn't build.")
    }

    @Test("each unfinished fact is told once a turn: a new one holds the answer again, an old one doesn't")
    func eachFactIsToldOnce() async throws {
        let (steps, asked) = try await run(
            unfinished: [],
            changing: [
                ["bob isn't made yet: it has no code."],
                ["bob isn't made yet: its code doesn't build."],
                ["bob isn't made yet: its code doesn't build."],
            ])
        #expect(
            steps == [
                "received", "noticed bob isn't made yet: it has no code.",
                "noticed bob isn't made yet: its code doesn't build.", "replied Bob isn't made yet.",
            ])
        #expect(asked.count == 3)
    }

    @Test("an answer over finished work is given as it is")
    func anAnswerOverFinishedWorkIsGiven() async throws {
        let (steps, asked) = try await run(unfinished: [])
        #expect(steps == ["received", "replied Bob is made."])
        #expect(asked.count == 1)
    }

    /// The turn, with its pages unfinished as `unfinished` says, or, when `changing` says, as each
    /// of its lists in turn, one each time they're asked.
    private func run(unfinished: [String], changing: [[String]] = []) async throws
        -> (steps: [String], asked: [[ModelEntry]])
    {
        let journal = Journal()
        let model = AnswersTwice()
        let definition = AgentDefinition(role: agentID.role, behavior: .init(systemPrompt: "sys"))
        let context: @Sendable () async -> TurnContext = { [agentID] in
            let promptContext = PromptContext(
                agentID: agentID, definition: definition,
                models: NonEmpty<[Model]>(Model(id: try! AgentModel("test/fake"), abilities: [.text])),
                history: await journal.history, contextManifest: ContextManifest(items: []),
                instructions: PromptAssemblyInstructions(task: "Rules: test."))
            return TurnContext(
                preparedRequest: assembleStandardPrompt(promptContext), promptContext: promptContext)
        }
        let pages = Unfinished(said: changing.isEmpty ? [unfinished] : changing)
        let loop = ReasoningLoop(
            agentID: agentID, authority: FullAuthority(),
            context: { await context() }, rebuildContext: { _ in await context() },
            endpoint: { _ in model },
            session: { _ in
                var session = AgentSession()
                session.offer(TurnTools(pages: pages))
                return session
            },
            emit: { event in await journal.record(event) }, recordActivity: { _ in },
            clock: ContinuousClock(), maxToolRounds: 2)

        let system = await ClusterSystem("unfinished") { $0.bindPort = Int.random(in: 30_000...40_000) }
        defer { system.shutDownOffTasks() }
        let connection = AgentConnection<String>(actorSystem: system) { _ in }
        try await loop.run(
            try Content("make bob"),
            opening: .received(.init(content: try Content("make bob"), at: Date())),
            through: connection)

        let steps = await journal.events.compactMap { event -> String? in
            guard case .history(let history) = event else { return nil }
            switch history {
            case .received: return "received"
            case .noticed(.unfinished(let things), _): return "noticed " + things.joined(separator: " ")
            case .replied(let reply): return "replied \(reply.content.asText)"
            default: return nil
            }
        }
        return (steps, model.requests.withLock { $0 })
    }
}

/// Pages whose work isn't finished, as they say: each list in turn, the last for good.
private final class Unfinished: ToolPages, Sendable {
    let said: Mutex<[[String]]>
    init(said: [[String]]) { self.said = Mutex(said) }
    func open(_ address: ToolPageAddress) async throws(ToolPageUnavailable) -> ToolPage { throw .gone }
    func unfinished() async -> [String] {
        said.withLock { said in said.count > 1 ? said.removeFirst() : said[0] }
    }
}

/// The agent's journal: its events, and the history they make.
private actor Journal {
    private(set) var events: [AgentEvent] = []
    private(set) var history = AgentHistory()

    func record(_ event: AgentEvent) {
        events.append(event)
        if case .history(let step) = event { history = (try? history.applying(step)) ?? history }
    }
}

/// A model that says Bob is made; asked again, that he isn't yet.
private final class AnswersTwice: ModelEndpoint, Sendable {
    let model = "test/fake"
    let effectiveContextWindow: Int? = 16_384
    let requests = Mutex<[[ModelEntry]]>([])

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        let attempt = requests.withLock { requests in
            requests.append(request.entries)
            return requests.count
        }
        return AsyncStream { continuation in
            let said = attempt == 1 ? "Bob is made." : "Bob isn't made yet."
            continuation.yield(.generated(try! Output(GeneratedContent(said))))
            continuation.finish()
        }
    }
}

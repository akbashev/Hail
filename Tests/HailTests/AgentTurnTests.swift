import AnyLanguageModel
import DistributedCluster
import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import ScopedEffect
import Synchronization
import Testing
import VirtualActors

@testable import HailAgentRuntime

/// A connection with an agent: its caller says what they like, when they like, and what the agent
/// does comes back. What they say while it answers joins the turn it's answering.
@Suite("Agent turns", .serialized)
struct AgentTurnTests {
    @Test("more said through the same connection while it answers joins the turn, and the answer answers all of it")
    func moreSaidJoinsTheTurn() async throws {
        let model = Listens()
        try await withAgent(model: model) { agent, system in
            let caller = Caller(system)
            model.holdNext()
            let first = Task { try await agent.stream("Find me a flight to Rome", through: caller.output) }
            try await model.until { $0 == 1 }
            let second = Task { try await agent.stream("and a hotel near the station", through: caller.output) }
            try await Self.until(within: .seconds(5)) { try await Self.said(inOpenTurnOf: agent) }
            model.letGo()
            try await first.value
            try await second.value
            let updates = await caller.untilTurnEnds()

            // One turn: everything on it is of the same turn. The first answer was discarded, and
            // the caller told so.
            #expect(Set(updates.map(\.turn)).count == 1)
            #expect(updates.contains { if case .modelOutputDiscarded = $0.event { true } else { false } })
            let reply = updates.compactMap { if case .responseRecorded(let content, _) = $0.event { content } else { nil } }
            #expect(reply == ["Answered: Find me a flight to Rome | and a hotel near the station"])
            // The model was asked again, with what was said meanwhile.
            #expect(model.asked.last == ["Find me a flight to Rome", "and a hotel near the station"])
            let history = try await agent.history()
            #expect(history.closed.count == 1)
            #expect(history.closed.first?.steps == [.said(try #require(Self.said(in: history)))])
        }
    }

    @Test("what's said after a turn is answered opens the next")
    func afterATurnTheNextOpens() async throws {
        try await withAgent(model: Listens()) { agent, system in
            let caller = Caller(system)
            try await agent.stream("Hi", through: caller.output)
            let first = await caller.untilTurnEnds()
            try await agent.stream("Book it", through: caller.output)
            let second = await caller.untilTurnEnds()
            #expect(Set(first.map(\.turn)).isDisjoint(with: Set(second.map(\.turn))))
            #expect(try await agent.history().closed.count == 2)
        }
    }

    @Test("a caller who stops waiting stops the turn")
    func stoppingWaitingCancelsTheTurn() async throws {
        let model = Listens()
        try await withAgent(model: model) { agent, system in
            let caller = Caller(system)
            model.holdNext()
            let call = Task { try await agent.stream("Tell me everything", through: caller.output) }
            try await model.until { $0 == 1 }
            call.cancel()
            await #expect(throws: AgentRuntimeError.cancelled) { try await call.value }
            guard case .cancelled? = try await agent.history().closed.last?.outcome else {
                Issue.record("The turn wasn't cancelled: \(try await agent.history().closed.last?.outcome as Any)")
                return
            }
        }
    }

    @Test("while it answers one caller, another is told it's busy")
    func anotherCallerIsBusy() async throws {
        let model = Listens()
        try await withAgent(model: model) { agent, system in
            let first = Caller(system)
            model.holdNext()
            let call = Task { try await agent.stream("Find me a flight", through: first.output) }
            try await model.until { $0 == 1 }

            let second = Caller(system)
            await #expect(throws: AgentRuntimeError.busy(.responding)) {
                try await agent.stream("Me too", through: second.output)
            }
            await #expect(throws: AgentRuntimeError.busy(.responding)) {
                let _: String = try await agent.respond("And me")
            }
            model.letGo()
            try await call.value
        }
    }

    @Test("a caller on another node joins a turn the same way")
    func acrossNodes() async throws {
        let model = Listens()
        try await withTwoNodes(model: model) { agent, callerNode, _, _ in
            let caller = Caller(callerNode)
            model.holdNext()
            let first = Task { try await agent.stream("Find me a flight to Rome", through: caller.output) }
            try await model.until { $0 == 1 }
            let second = Task { try await agent.stream("and a hotel near the station", through: caller.output) }
            try await Self.until(within: .seconds(5)) { try await Self.said(inOpenTurnOf: agent) }
            model.letGo()
            try await first.value
            try await second.value
            let updates = await caller.untilTurnEnds()
            let reply = updates.compactMap { if case .responseRecorded(let content, _) = $0.event { content } else { nil } }
            #expect(reply == ["Answered: Find me a flight to Rome | and a hotel near the station"])
        }
    }

    @Test("a slow caller doesn't slow the turn: it gets what waited, at once, and the newest partial")
    func aSlowCallerDoesntSlowTheTurn() async throws {
        let model = Writes(partials: 30)
        try await withAgent(model: model) { agent, system in
            let received = Received()
            let slow = AgentConnection<String>(actorSystem: system) { update in
                try await Task.sleep(for: .milliseconds(100))
                received.add(update)
            }
            try await agent.stream("Write it out", through: slow)

            // The model wrote all of it while the caller was still taking the first updates.
            #expect(try #require(model.writing) < .milliseconds(1_500))
            // The caller got fewer partials than were written, the newest last, then the reply and
            // the turn's end, all before its call returned.
            let partials = received.updates.compactMap { if case .modelOutputPartialUpdated(let text, _) = $0.event { text } else { nil } }
            #expect(partials.count < 30)
            #expect(partials.last == Writes.text(upTo: 30))
            let last = received.updates.suffix(2).map(\.event)
            guard case .responseRecorded? = last.first, case .runCompleted? = last.last else {
                Issue.record("The turn's end didn't arrive last: \(last)")
                return
            }
        }
    }

    @Test("an outbox keeps of partials waiting one after another only the newest, and the rest in order")
    func outbox() {
        let turn = TurnID()
        func partial(_ text: String) -> AgentRunUpdate<String> {
            AgentRunUpdate(turn: turn, event: .modelOutputPartialUpdated(content: text, at: Date()))
        }
        let status = AgentRunUpdate<String>(turn: turn, event: .status(GeneratedContent("thinking"), at: Date()))
        var outbox = Outbox<String>()
        for update in [partial("a"), partial("ab"), status, partial("abc"), partial("abcd")] { outbox.add(update) }
        let waiting = outbox.take()
        #expect(waiting.map { if case .modelOutputPartialUpdated(let text, _) = $0.event { text } else { "status" } } == ["ab", "status", "abcd"])
        #expect(outbox.take().isEmpty)
    }

    /// Whether more was said in the turn `agent` is answering.
    static func said(inOpenTurnOf agent: Agent) async throws -> Bool {
        try await agent.history().open?.steps.contains { if case .said = $0 { true } else { false } } ?? false
    }

    // MARK: - Fixtures

    static func said(in history: AgentHistory) -> AgentHistory.Input? {
        history.closed.flatMap(\.steps).compactMap { if case .said(let input) = $0 { input } else { nil } }.first
    }

    func withAgent(model: any ModelEndpoint, _ body: (Agent, ClusterSystem) async throws -> Void) async throws {
        let store = MemoryEventStore()
        let system = await Self.node("connections", store: store, model: model)
        defer { _ = try? system.shutdown() }
        let node = await VirtualNode(actorSystem: system)
        system.cluster.join(endpoint: system.cluster.endpoint)
        try await system.cluster.joined(within: .seconds(30))
        let agent = try await system.agent(AgentID(role: Role("planner"), contextID: AgentContextID("trip-\(UUID().uuidString)")))
        try await body(agent, system)
        _ = node
    }

    /// An agent on one node, and a caller's node holding it from elsewhere. Only the agents' node
    /// hosts virtual actors; the callers' node holds references to them, which reach them there.
    func withTwoNodes(
        model: Listens, _ body: (_ agent: Agent, _ callers: ClusterSystem, _ agents: ClusterSystem, _ id: AgentID) async throws -> Void
    ) async throws {
        let store = MemoryEventStore()
        // The agents' node leads the cluster, as the lowest address: it hosts the singleton that
        // places virtual actors, which stays put when a callers' node leaves.
        let agents = await Self.node("connections-agents", store: store, model: model, ports: 30_000...34_999)
        let callers = await Self.node("connections-callers", store: store, model: model, ports: 35_000...39_999)
        defer {
            _ = try? agents.shutdown()
            _ = try? callers.shutdown()
        }
        let host = await VirtualNode(actorSystem: agents)
        agents.cluster.join(endpoint: agents.cluster.endpoint)
        callers.cluster.join(endpoint: agents.cluster.endpoint)
        try await agents.cluster.waitFor(callers.cluster.node, .up, within: .seconds(10))
        let id = AgentID(role: Role("planner"), contextID: AgentContextID("trip-\(UUID().uuidString)"))
        try await body(try await callers.agent(id), callers, agents, id)
        // Its model's endpoint was made where it lives: on the agents' node.
        #expect(Set(model.madeOn) == [agents.cluster.node])
        _ = host
    }

    static func node(
        _ name: String, store: MemoryEventStore, model: any ModelEndpoint, ports: ClosedRange<Int> = 30_000...40_000
    ) async -> ClusterSystem {
        await ClusterSystem(name) {
            $0.bindPort = Int.random(in: ports)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin(factory: { _ in store }))
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: Self.runtime(model: model))
        }
    }

    static func runtime(model: any ModelEndpoint) -> AgentRuntimePlugin {
        let workspace = FileManager.default.temporaryDirectory.appending(path: "connections-\(UUID().uuidString)")
        return try! AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, system in
                (model as? Listens)?.made(on: system.cluster.node)
                return model
            },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in ModelConfiguration(model: try AgentModel("test/model")) }
        )
    }

    /// Waits, a little at a time, for something to be so. Asking may fail meanwhile, as when the
    /// cluster is still settling after a node left: it's asked again, until the time's up.
    static func until(within limit: Duration, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if (try? await condition()) == true { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try await condition())
    }
}

/// A caller's side: its stream, and what has come back on it.
actor Caller {
    nonisolated let output: AgentConnection<String>
    private var received: AsyncStream<AgentRunUpdate<String>>.Iterator

    init(_ system: ClusterSystem) {
        let (updates, continuation) = AsyncStream.makeStream(of: AgentRunUpdate<String>.self)
        self.output = AgentConnection(actorSystem: system) { continuation.yield($0) }
        self.received = updates.makeAsyncIterator()
    }

    /// What came back until a turn ended: answered, failed or cancelled.
    func untilTurnEnds() async -> [AgentRunUpdate<String>] {
        var collected: [AgentRunUpdate<String>] = []
        var iterator = received
        defer { received = iterator }
        while let update = await iterator.next(isolation: self) {
            collected.append(update)
            switch update.event {
            case .runCompleted, .runFailed: return collected
            default: continue
            }
        }
        return collected
    }
}

/// A model that answers with what it was told, and can hold an answer until it's let go. What
/// each request told it is kept.
final class Listens: ModelEndpoint, Sendable {
    let model = "test/model"
    let effectiveContextWindow: Int? = 16_384

    /// Whether it holds: not, the next request it gets, or the one it's holding.
    private enum Hold {
        case off
        case next
        case holding([CheckedContinuation<Void, Never>])
    }

    private let requests = Mutex<[[String]]>([])
    private let nodes = Mutex<[Cluster.Node]>([])
    private let hold = Mutex(Hold.off)

    /// What each request told it, in order: the texts of what was said.
    var asked: [[String]] { requests.withLock { $0 } }
    /// The nodes it was made on, for an agent there, in order.
    var madeOn: [Cluster.Node] { nodes.withLock { $0 } }
    func made(on node: Cluster.Node) { nodes.withLock { $0.append(node) } }

    /// Holds the answer to the next request it gets, until it's let go.
    func holdNext() { hold.withLock { $0 = .next } }

    /// Lets the held answer go.
    func letGo() {
        let waiting = hold.withLock { hold -> [CheckedContinuation<Void, Never>] in
            defer { hold = .off }
            if case .holding(let waiting) = hold { return waiting }
            return []
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Waits until it's been asked as many times as `count` says.
    func until(_ count: @escaping @Sendable (Int) -> Bool) async throws {
        try await AgentTurnTests.until(within: .seconds(10)) { count(self.asked.count) }
    }

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        let said = request.entries.compactMap { entry -> String? in
            guard case .prompt(let prompt) = entry else { return nil }
            return prompt.segments.compactMap { if case .text(let text) = $0 { text.content } else { nil } }.joined()
        }
        requests.withLock { $0.append(said) }
        let holds = hold.withLock { hold -> Bool in
            guard case .next = hold else { return false }
            hold = .holding([])
            return true
        }
        return AsyncStream { continuation in
            let answering = Task {
                if holds { await self.waitToBeLetGo() }
                guard !Task.isCancelled else { return continuation.finish() }
                continuation.yield(.generated(try! Output(GeneratedContent("Answered: \(said.joined(separator: " | "))"))))
                continuation.finish()
            }
            continuation.onTermination = { _ in answering.cancel() }
        }
    }

    private func waitToBeLetGo() async {
        await withCheckedContinuation { continuation in
            let waiting = hold.withLock { hold -> Bool in
                guard case .holding(let waiting) = hold else { return false }
                hold = .holding(waiting + [continuation])
                return true
            }
            if !waiting { continuation.resume() }
        }
    }
}

/// What a caller got, in order.
final class Received: Sendable {
    private let got = Mutex<[AgentRunUpdate<String>]>([])
    func add(_ update: AgentRunUpdate<String>) { got.withLock { $0.append(update) } }
    var updates: [AgentRunUpdate<String>] { got.withLock { $0 } }
}

/// A model that writes its answer word by word, as fast as it's read, and says how long that took.
final class Writes: ModelEndpoint, Sendable {
    let model = "test/model"
    let effectiveContextWindow: Int? = 16_384
    let partials: Int
    private let took = Mutex<Duration?>(nil)

    init(partials: Int) { self.partials = partials }

    /// How long writing it out took, from its first word to its answer being read.
    var writing: Duration? { took.withLock { $0 } }

    static func text(upTo count: Int) -> String { (1...count).map { "w\($0)" }.joined(separator: " ") }

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        let writes = self
        let started = ContinuousClock.now
        return AsyncStream { continuation in
            for count in 1...writes.partials {
                continuation.yield(.partialUpdated(GeneratedContent(Self.text(upTo: count))))
            }
            continuation.yield(.generated(try! Output(GeneratedContent(Self.text(upTo: writes.partials)))))
            continuation.finish()
            continuation.onTermination = { _ in writes.took.withLock { $0 = ContinuousClock.now - started } }
        }
    }
}

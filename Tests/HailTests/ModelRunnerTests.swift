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

/// An agent's model runs on its runner, on a node its provider can run on, while the agent and
/// its tools stay where the agent is.
@Suite("Model runners", .serialized)
struct ModelRunnerTests {
    @Test("a model on another node calls the agent's tools through its turn")
    func aModelOnAnotherNodeCallsTheAgentsToolsThroughItsTurn() async throws {
        let seen = Seen()
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "model-runner-\(UUID().uuidString)")
        let mac = await Self.node("runner-mac", store: store, seen: seen, workspace: workspace)
        let linux = await Self.node("runner-linux", store: store, seen: seen, workspace: workspace)
        defer {
            _ = try? mac.shutdown()
            _ = try? linux.shutdown()
        }
        let nodes = (await VirtualNode(actorSystem: mac, tags: [.foundationModels]), await VirtualNode(actorSystem: linux))
        mac.cluster.join(endpoint: mac.cluster.endpoint)
        linux.cluster.join(endpoint: mac.cluster.endpoint)
        try await mac.cluster.waitFor(linux.cluster.node, .up, within: .seconds(10))
        // Until the router has seen both nodes, it places on the one it knows.
        try await Task.sleep(for: .seconds(2))

        // Agents, and their runners, spread over both nodes by their ids: enough of them that a
        // runner placed anywhere would land on the node without Foundation Models.
        var agentsOn: [Cluster.Node: Int] = [:]
        for index in 0..<12 {
            let agentID = AgentID(role: Role("scout"), contextID: AgentContextID("runner-\(index)"))
            let agent = try await linux.agent(agentID)
            let reply: String = try await agent.respond("Where are you?")
            // The tool runs in the agent's turn, on its node: what the model answers comes from there.
            let toolRanOn = try #require(seen.toolNodes.last)
            #expect(reply == "The tool ran on \(toolRanOn).")
            agentsOn[toolRanOn, default: 0] += 1
        }
        #expect(agentsOn[linux.cluster.node, default: 0] > 0, "No agent was placed without Foundation Models: \(agentsOn)")
        // Every endpoint for the Apple model was made on the node that has it, wherever its agent was.
        #expect(!seen.endpointNodes.isEmpty)
        #expect(Set(seen.endpointNodes) == [mac.cluster.node])
        _ = nodes
    }

    static func node(_ name: String, store: MemoryEventStore, seen: Seen, workspace: URL) async -> ClusterSystem {
        await ClusterSystem(name) {
            $0.bindPort = Int.random(in: 30_000...40_000)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin { _ in store })
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: Self.runtime(seen: seen, workspace: workspace))
        }
    }

    static func runtime(seen: Seen, workspace: URL) -> AgentRuntimePlugin {
        try! AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, system in
                seen.endpoint(on: system.cluster.node)
                return AsksWhere()
            },
            turnToolsProvider: { _, system in
                TurnTools(tools: [WhereTool(node: system.cluster.node, seen: seen)])
            },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in ModelConfiguration(model: try AgentModel("system/test")) }
        )
    }
}

/// Where the test saw endpoints made and tools run.
final class Seen: Sendable {
    private let endpoints = Mutex<[Cluster.Node]>([])
    private let tools = Mutex<[Cluster.Node]>([])

    func endpoint(on node: Cluster.Node) { endpoints.withLock { $0.append(node) } }
    func tool(on node: Cluster.Node) { tools.withLock { $0.append(node) } }
    var endpointNodes: [Cluster.Node] { endpoints.withLock { $0 } }
    var toolNodes: [Cluster.Node] { tools.withLock { $0 } }
}

/// A model that calls `where` once, then answers with what it said.
private final class AsksWhere: ModelEndpoint, Sendable {
    let model = "system/test"
    let effectiveContextWindow: Int? = 16_384

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        AsyncStream { continuation in
            Task {
                let (reply, answer) = ToolReply.awaiting()
                continuation.yield(
                    .toolCall(
                        ModelToolCall(
                            call: ToolCall(id: "where-1", name: "where", arguments: GeneratedContent(properties: [:])),
                            reply: reply)))
                if let answered = await answer.first(where: { _ in true }) {
                    continuation.yield(
                        .generated(try! Output(GeneratedContent("The tool ran on \(answered.result.output.textRepresentation)."))))
                }
                continuation.finish()
            }
        }
    }
}

/// Says which node it runs on.
@Tool("where", description: "The node this runs on.")
struct WhereTool {
    let node: Cluster.Node
    let seen: Seen

    var schema: ToolDefinition {
        ToolDefinition(name: name, description: description, parameters: WhereInput.generationSchema)
    }

    func effect(for input: WhereInput) throws -> ClockEffect { ClockEffect() }

    func run(_ input: WhereInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>)
        async throws -> CallReturn
    {
        seen.tool(on: node)
        return .text("\(node)")
    }
}

@Generable
struct WhereInput: Sendable {}

/// Events kept in memory, shared by every node of the test.
actor MemoryEventStore: EventStore {
    private struct Kept {
        let id: PersistenceID
        let sequenceNumber: Int64
        let tags: Set<EventTag>
        let data: Data
    }

    private var journal: [Kept] = []

    func persistEvent<Event: Codable & Sendable>(
        _ event: Event, id: PersistenceID, sequenceNumber: Int64, tags: Set<EventTag>
    ) throws {
        guard !journal.contains(where: { $0.id == id && $0.sequenceNumber == sequenceNumber }) else {
            throw DuplicateEvent()
        }
        journal.append(Kept(id: id, sequenceNumber: sequenceNumber, tags: tags, data: try JSONEncoder().encode(event)))
    }

    func eventStream<Event: Codable & Sendable>(id: PersistenceID, fromSequenceNumber: Int64) throws -> EventStream<Event> {
        try envelopes { kept, _ in kept.id == id && kept.sequenceNumber >= fromSequenceNumber }
    }

    func currentEventsByTag<Event: Codable & Sendable>(_ tag: EventTag, after offset: Offset) throws -> EventStream<Event> {
        try envelopes { kept, at in kept.tags.contains(tag) && at > offset }
    }

    private func envelopes<Event: Codable & Sendable>(_ included: (Kept, Offset) -> Bool) throws -> EventStream<Event> {
        let envelopes = try journal.enumerated().compactMap { index, kept -> EventEnvelope<Event>? in
            let offset = Offset(Int64(index + 1))
            guard included(kept, offset) else { return nil }
            return EventEnvelope(
                persistenceID: kept.id, sequenceNumber: kept.sequenceNumber, offset: offset,
                event: try JSONDecoder().decode(Event.self, from: kept.data))
        }
        return AsyncThrowingStream { continuation in
            for envelope in envelopes { continuation.yield(envelope) }
            continuation.finish()
        }
    }

    struct DuplicateEvent: Error {}
}

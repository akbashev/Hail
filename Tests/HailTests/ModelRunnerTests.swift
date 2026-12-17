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
            mac.shutDownOffTasks()
            linux.shutDownOffTasks()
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
            let reply: String = try await agent.respond(to: "Where are you?")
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

    @Test("a model and a tool that each take longer than a call to another node may still answer")
    func aSlowModelAndASlowToolStillAnswer() async throws {
        let seen = Seen()
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "model-runner-\(UUID().uuidString)")
        // A call to another node times out after a second; the model and the tool each take longer.
        let slow = Duration.milliseconds(1_500)
        let mac = await Self.node(
            "slow-mac", store: store, seen: seen, workspace: workspace, timeout: .seconds(1), taking: slow)
        let linux = await Self.node(
            "slow-linux", store: store, seen: seen, workspace: workspace, timeout: .seconds(1), taking: slow)
        defer {
            mac.shutDownOffTasks()
            linux.shutDownOffTasks()
        }
        let nodes = (await VirtualNode(actorSystem: mac, tags: [.foundationModels]), await VirtualNode(actorSystem: linux))
        mac.cluster.join(endpoint: mac.cluster.endpoint)
        linux.cluster.join(endpoint: mac.cluster.endpoint)
        try await mac.cluster.waitFor(linux.cluster.node, .up, within: .seconds(10))
        try await Task.sleep(for: .seconds(2))

        // Asked until an agent is placed on the node without Foundation Models, so its model runs on
        // the other node: each reply, read through the caller's stream, which asks in short calls.
        var answeredAcrossNodes = false
        for index in 0..<12 where !answeredAcrossNodes {
            let agentID = AgentID(role: Role("scout"), contextID: AgentContextID("slow-\(index)"))
            let agent = try await linux.agent(agentID)
            // What the model adds to its reply comes with it, frame by frame, in order, at its part.
            var pieces: [Frame] = []
            var indexes: [Int] = []
            var reply: String?
            for try await update in agent.streamResponse(to: "Where are you?", generating: String.self) {
                switch update.event {
                case .modelOutputAdded(let frame, let index, _):
                    pieces.append(frame)
                    indexes.append(index)
                case .responseRecorded(let content, _): reply = content
                default: break
                }
            }
            let toolRanOn = try #require(seen.toolNodes.last)
            #expect(reply == "The tool ran on \(toolRanOn).")
            #expect(pieces == AsksWhere.pieces)
            #expect(indexes == [1, 1, 1, 1])
            answeredAcrossNodes = toolRanOn == linux.cluster.node
        }
        #expect(answeredAcrossNodes, "No agent was placed without Foundation Models")
        #expect(Set(seen.endpointNodes) == [mac.cluster.node])
        _ = nodes
    }

    @Test("an agent is followed from either node, through a turn longer than a call to another node")
    func anAgentIsFollowedFromEitherNode() async throws {
        let seen = Seen()
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "model-runner-\(UUID().uuidString)")
        // A call to another node times out after a second; the model and the tool each take longer.
        let slow = Duration.milliseconds(1_500)
        let mac = await Self.node(
            "follow-mac", store: store, seen: seen, workspace: workspace, timeout: .seconds(1), taking: slow)
        let linux = await Self.node(
            "follow-linux", store: store, seen: seen, workspace: workspace, timeout: .seconds(1), taking: slow)
        defer {
            mac.shutDownOffTasks()
            linux.shutDownOffTasks()
        }
        let nodes = (await VirtualNode(actorSystem: mac, tags: [.foundationModels]), await VirtualNode(actorSystem: linux))
        mac.cluster.join(endpoint: mac.cluster.endpoint)
        linux.cluster.join(endpoint: mac.cluster.endpoint)
        try await mac.cluster.waitFor(linux.cluster.node, .up, within: .seconds(10))
        try await Task.sleep(for: .seconds(2))

        // Followed from both nodes, so one of them follows it from the other node, whichever it's on.
        let agentID = AgentID(role: Role("scout"), contextID: AgentContextID("followed"))
        let followers = [try await mac.agent(agentID), try await linux.agent(agentID)].map { agent in
            Task { () -> [String] in
                var seen: [String] = []
                for try await activity in agent {
                    switch activity {
                    case .turn(.started, _): seen.append("started")
                    case .turn(.progress(.toolCalled(let call)), _): seen.append("called \(call.name)")
                    case .turn(.completed, _):
                        seen.append("completed")
                        return seen
                    default: break
                    }
                }
                return seen
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        let reply: String = try await linux.agent(agentID).respond(to: "Where are you?")
        let toolRanOn = try #require(seen.toolNodes.last)
        #expect(reply == "The tool ran on \(toolRanOn).")
        for follower in followers {
            #expect(try await follower.value == ["started", "called where", "completed"])
        }
        _ = nodes
    }

    static func node(
        _ name: String, store: MemoryEventStore, seen: Seen, workspace: URL, timeout: Duration = .seconds(5),
        taking: Duration = .zero
    ) async -> ClusterSystem {
        await ClusterSystem(name) {
            $0.remoteCall.defaultTimeout = timeout
            $0.bindPort = Int.random(in: 30_000...40_000)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin { _ in store })
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: Self.runtime(seen: seen, workspace: workspace, taking: taking))
        }
    }

    static func runtime(seen: Seen, workspace: URL, taking: Duration = .zero) -> AgentRuntimePlugin {
        try! AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, system in
                seen.endpoint(on: system.cluster.node)
                return AsksWhere(taking: taking)
            },
            turnToolsProvider: { _, system in
                TurnTools(tools: [WhereTool(node: system.cluster.node, seen: seen, taking: taking)])
            },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in NonEmpty<[Model]>(Model(id: try AgentModel("system/test"), abilities: [.text])) }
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

/// A model that calls `where` once, then answers with what it said: taking `taking` before each.
private final class AsksWhere: ModelEndpoint, Sendable {
    let model = "system/test"
    let effectiveContextWindow: Int? = 16_384
    let taking: Duration

    /// What it adds to its reply, beside its text: two pieces of audio.
    static let pieces: [Frame] = [
        .start(Header(MediaType(rawValue: "audio/wav"))), .chunk(Data([1, 2, 3])), .chunk(Data([4, 5])), .end,
    ]

    init(taking: Duration) {
        self.taking = taking
    }

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        AsyncStream { continuation in
            Task { [taking] in
                try? await Task.sleep(for: taking)
                let (reply, answer) = ToolReply.awaiting()
                continuation.yield(
                    .toolCall(
                        ModelToolCall(
                            call: ToolCall(id: "where-1", name: "where", arguments: GeneratedContent(properties: [:])),
                            reply: reply)))
                if let answered = await answer.first(where: { _ in true }) {
                    try? await Task.sleep(for: taking)
                    for piece in Self.pieces { continuation.yield(.added(piece, at: 1)) }
                    continuation.yield(
                        .generated(try! Output(GeneratedContent("The tool ran on \(answered.result.output.textRepresentation)."))))
                }
                continuation.finish()
            }
        }
    }
}

/// Says which node it runs on, taking `taking` to.
@Tool("where", description: "The node this runs on.")
struct WhereTool {
    let node: Cluster.Node
    let seen: Seen
    let taking: Duration

    var schema: ToolDefinition {
        ToolDefinition(name: name, description: description, parameters: WhereInput.generationSchema)
    }

    func effect(for input: WhereInput) throws -> ClockEffect { ClockEffect() }

    func run(_ input: WhereInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>)
        async throws -> CallReturn
    {
        try await Task.sleep(for: taking)
        seen.tool(on: node)
        return .text("\(node)")
    }
}

@Generable
struct WhereInput: Sendable {}

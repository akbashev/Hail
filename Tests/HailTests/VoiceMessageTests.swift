import AnyLanguageModel
import AnySpeechModel
import DistributedCluster
import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import HailModelRuntime
import ScopedEffect
import Synchronization
import Testing
import VirtualActors

@testable import HailAgentRuntime

/// A voice message said to an agent: its model that hears puts it in words, and the agent takes the
/// words as it takes anything typed. Its history holds the text, whichever models the agent has.
@Suite("Voice messages", .serialized)
struct VoiceMessageTests {
    @Test("a voice message is heard once, and saved and answered as text")
    func voiceMessageIsHeardAndAnswered() async throws {
        let hears = Hears(saying: "What's the weather in Berlin?")
        try await withAgent(hearing: hears) { agent in
            let voice = Content(.audio(Media(.m4a, .data(Data("sound".utf8)))))

            // What the caller is told was said is the text, and the answer answers it.
            let (received, reply) = try await Self.said(voice, to: agent)
            #expect(received == ["What's the weather in Berlin?"])
            #expect(reply == "Answered: What's the weather in Berlin?")

            // The history holds the text, and nothing else of the voice message.
            let history = try await agent.history()
            #expect(history.closed.map(\.input.content) == [try Content("What's the weather in Berlin?")])
            #expect(hears.asked == 1)
        }
    }

    @Test("a voice message that can't be heard fails the run, and nothing of it is saved")
    func voiceMessageNotHeardFails() async throws {
        try await withAgent(hearing: Hears(saying: nil)) { agent in
            let voice = Content(.audio(Media(.m4a, .data(Data("sound".utf8)))))

            await #expect(throws: AgentRuntimeError.self) {
                _ = try await Self.said(voice, to: agent)
            }
            let history = try await agent.history()
            #expect(history.closed.isEmpty && history.open == nil)
        }
    }

    @Test("an image that can't be seen is told to the answering model in its place, and the rest is answered")
    func imageNotSeenIsANote() async throws {
        try await withAgent(hearing: Hears(saying: nil)) { agent in
            let photo = Part.image(Media(.png, .data(Data("pixels".utf8))))
            let asked = Content(.text(try Text("Is this dress right for a wedding?")), photo)

            let (received, reply) = try await Self.said(asked, to: agent)

            let read = "Is this dress right for a wedding?\n[An image was sent here, which couldn't be seen.]"
            #expect(received == [read])
            #expect(reply == "Answered: " + read)
        }
    }

    /// What the caller is told was said, and the reply, for `content` said to `agent`.
    static func said(_ content: Content, to agent: Agent) async throws -> (received: [String], reply: String?) {
        var received: [String] = []
        var reply: String?
        for try await update in agent.streamResponse(to: content, generating: String.self) {
            switch update.event {
            case .received(let input, _): received.append(input.content.asText)
            case .responseRecorded(let content, _): reply = content
            default: break
            }
        }
        return (received, reply)
    }

    /// An agent whose models are one that answers, one that hears, as `hearing` does, and one that
    /// sees, which always fails.
    func withAgent(hearing: Hears, _ body: (Agent) async throws -> Void) async throws {
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "voice-\(UUID().uuidString)")
        let runtime = try AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { request, _ -> (any ModelEndpoint)? in
                request.model == "test/sees" ? Fails() : Answers()
            },
            speechModelProvider: { _, _, _ in hearing },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in
                NonEmpty<[Model]>(
                    Model(id: try AgentModel("test/answers"), abilities: [.text]),
                    Model(id: try AgentModel("test/hears"), abilities: [.hear]),
                    Model(id: try AgentModel("test/sees"), abilities: [.see]))
            })
        let system = await ClusterSystem("voice") {
            $0.bindPort = Int.random(in: 30_000...40_000)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin(factory: { _ in store }))
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: runtime)
        }
        defer { system.shutDownOffTasks() }
        let node = await VirtualNode(actorSystem: system)
        system.cluster.join(endpoint: system.cluster.endpoint)
        try await system.cluster.joined(within: .seconds(30))
        try await body(
            try await system.agent(AgentID(role: Role("planner"), contextID: AgentContextID("voice-\(UUID().uuidString)"))))
        _ = node
    }
}

/// A model that fails whatever it's asked.
private struct Fails: ModelEndpoint {
    let model = "test/sees"

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        AsyncStream { continuation in
            continuation.yield(.failed(.unavailable))
            continuation.finish()
        }
    }
}

/// A model that answers with the last thing it was told.
private struct Answers: ModelEndpoint {
    let model = "test/answers"
    let effectiveContextWindow: Int? = 16_384

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        var told = ""
        for case .prompt(let content) in request.entries { told = content.asText }
        let answer = "Answered: " + told
        return AsyncStream { continuation in
            do {
                continuation.yield(.generated(try Output(GeneratedContent(answer))))
            } catch {
                continuation.yield(.failed(.answerOutOfShape(written: answer)))
            }
            continuation.finish()
        }
    }
}

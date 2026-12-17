import AnyLanguageModel
import AnySpeechModel
import DistributedCluster
import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import HailModelRuntime
import ScopedEffect
import Testing
import VirtualActors

@testable import HailAgentRuntime

/// A caller that asks to hear the answer: the agent's model that answers writes it, its model that
/// talks says it as it's written, and the history keeps the text.
@Suite("Answers said aloud", .serialized)
struct SpokenAnswerTests {
    @Test("an answer asked for aloud comes as its text, its audio in pieces, and then whole")
    func answerIsSaidAsItsWritten() async throws {
        let rate = try AnySpeechModel.SampleRate(hertz: 24_000)
        let talks = Talks(chunk: AudioChunk(samples: [0, 1], sampleRate: rate))
        try await withAgent(talking: talks) { agent in
            var texts: [String] = []
            var pieces = 0
            var piecesBeforeAnswer = 0
            var sound: [Frame] = []
            var answer: Spoken?
            for try await update in agent.streamResponse(to: "What's the weather?", generating: Spoken.self) {
                switch update.event {
                case .modelOutputPartialUpdated(let text, _): texts.append(text)
                case .modelOutputAdded(let frame, let index, _):
                    #expect(index == 1)
                    sound.append(frame)
                    if case .chunk = frame { pieces += 1 }
                case .responseRecorded(let spoken, _):
                    answer = spoken
                    piecesBeforeAnswer = pieces
                default: break
                }
            }

            // The text so far comes as it's written: of what waits for the caller, only the newest.
            #expect(texts.last == "It's sunny. The high is four degrees.")
            #expect(answer == Spoken(text: "It's sunny. The high is four degrees."))
            // Each sentence was said, and all of it before the answer was given whole.
            #expect(talks.said == ["It's sunny.", "The high is four degrees."])
            #expect(pieces == 2 && piecesBeforeAnswer == 2)
            // Its sound says what it is once, as it starts, and ends.
            #expect(sound.first == .start(Header(MediaType(rawValue: "audio/pcm;rate=24000"))))
            #expect(sound.last == .end)
            #expect(sound.count == 4)
            // The history keeps the text.
            let history = try await agent.history()
            #expect(history.closed.map(\.outcome) .count == 1)
        }
    }

    @Test("an agent none of whose models talks says so to a caller that asks to hear it")
    func noModelThatTalks() async throws {
        try await withAgent(talking: nil) { agent in
            await #expect(throws: (any Error).self) {
                for try await _ in agent.streamResponse(to: "What's the weather?", generating: Spoken.self) {}
            }
        }
    }

    /// An agent whose models are one that answers, in two steps, and, when `talking` is given, one
    /// that talks as it does.
    func withAgent(talking: Talks?, _ body: (Agent) async throws -> Void) async throws {
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "spoken-\(UUID().uuidString)")
        let runtime = try AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, _ -> (any ModelEndpoint)? in WritesInTwo() },
            speechModelProvider: { _, _, _ in talking },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in
                let answers = Model(id: try AgentModel("test/answers"), abilities: [.text])
                guard talking != nil else { return NonEmpty<[Model]>(answers) }
                return NonEmpty<[Model]>(answers, Model(id: try AgentModel("openai/talks"), abilities: [.talk]))
            })
        let system = await ClusterSystem("spoken") {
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
            try await system.agent(AgentID(role: Role("planner"), contextID: AgentContextID("spoken-\(UUID().uuidString)"))))
        _ = node
    }
}

/// A model that writes its answer in two steps: a first sentence, then the whole of it.
private struct WritesInTwo: ModelEndpoint {
    let model = "test/answers"
    let effectiveContextWindow: Int? = 16_384

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        AsyncStream { continuation in
            let whole = "It's sunny. The high is four degrees."
            continuation.yield(.partialUpdated(GeneratedContent("It's sunny.")))
            continuation.yield(.partialUpdated(GeneratedContent(whole)))
            do {
                continuation.yield(.generated(try Output(GeneratedContent(whole))))
            } catch {
                continuation.yield(.failed(.answerOutOfShape(written: whole)))
            }
            continuation.finish()
        }
    }
}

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

/// Someone speaking to an agent, given as their audio arrives: the agent's model that hears takes
/// it as it comes, and each thing said, once whole, is one input: received, taken and answered as
/// text.
@Suite("Hearing as it's said", .serialized)
struct LiveHearingTests {
    @Test("audio given as it arrives is heard as it's said, and answered once it's whole")
    func audioIsHeardAsItArrives() async throws {
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "live-\(UUID().uuidString)")
        let runtime = try AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, _ -> (any ModelEndpoint)? in AnswersWhatItsTold() },
            speechModelProvider: { _, _, _ in HearsAsItsSaid() },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in
                NonEmpty<[Model]>(
                    Model(id: try AgentModel("test/answers"), abilities: [.text]),
                    Model(id: try AgentModel("openai/hears"), abilities: [.hear]))
            })
        let system = await ClusterSystem("live") {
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
        let agent = try await system.agent(
            AgentID(role: Role("planner"), contextID: AgentContextID("live-\(UUID().uuidString)")))

        // Two stretches of someone speaking, then they stop.
        let rate = try AnySpeechModel.SampleRate(hertz: 16_000)
        let (microphone, speaking) = AsyncStream.makeStream(of: AudioChunk.self)
        speaking.yield(AudioChunk(samples: [0.1, 0.2], sampleRate: rate))
        speaking.yield(AudioChunk(samples: [0.3, 0.4], sampleRate: rate))
        speaking.finish()

        var received: [String] = []
        var reply: String?
        for try await update in agent.streamResponse(to: microphone, generating: String.self) {
            switch update.event {
            case .received(let input, _): received.append(input.content.asText)
            case .responseRecorded(let content, _): reply = content
            default: break
            }
        }

        // What was said, received once it's whole, as one input: nothing of it before.
        #expect(received == ["What's the weather?"])
        #expect(reply == "Answered: What's the weather?")
        // The history holds the text, and nothing of the audio.
        let history = try await agent.history()
        #expect(history.closed.map(\.input.content) == [try Content("What's the weather?")])
        _ = node
    }
}

extension LiveHearingTests {
    @Test("what's said about a message is read in front of it, spoken or typed alike, while both arrive at once")
    func aMessageComesWithWhatsSaidAboutIt() async throws {
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "live-\(UUID().uuidString)")
        let runtime = try AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, _ -> (any ModelEndpoint)? in AnswersWhatItsTold() },
            speechModelProvider: { _, _, _ in HearsAsItsSaid() },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in
                NonEmpty<[Model]>(
                    Model(id: try AgentModel("test/answers"), abilities: [.text]),
                    Model(id: try AgentModel("openai/hears"), abilities: [.hear]))
            })
        let system = await ClusterSystem("live") {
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
        let agent = try await system.agent(
            AgentID(role: Role("planner"), contextID: AgentContextID("live-\(UUID().uuidString)")))

        // Ann speaks, and Bob types while she does: each message says who it's from.
        let rate = try AnySpeechModel.SampleRate(hertz: 16_000)
        let stretch = try #require(try Media<AudioFormat>(AudioChunk(samples: [0.1, 0.2], sampleRate: rate)).source.data)
        let (sound, speaking) = AsyncStream.makeStream(of: Data.self)
        let ann = GeneratedContent(properties: ["from": "Ann"])
        let bob = GeneratedContent(properties: ["from": "Bob"])
        let (messages, giving) = AsyncStream.makeStream(of: HailCore.Message.self)
        giving.yield(HailCore.Message(about: ann, .bytes(of: MediaType(rawValue: "audio/pcm;rate=16000")), sound))
        speaking.yield(stretch)
        giving.yield(try HailCore.Message(about: bob, "And the time?"))
        speaking.yield(stretch)
        speaking.finish()
        giving.finish()

        var received: [Content] = []
        for try await update in agent.streamResponse(to: messages, generating: String.self) {
            if case .received(let input, _) = update.event { received.append(input.content) }
        }

        // Each as one input, once it's whole: what's said about it, then what was said.
        let spoken = Content(.structured(ann)).appending(try Content("What's the weather?"))
        let typed = Content(.structured(bob)).appending(try Content("And the time?"))
        #expect(Set(received.map(\.asText)) == Set([spoken, typed].map(\.asText)))
        #expect(received.count == 2)
        #expect(received.contains(spoken))
        #expect(received.contains(typed))
        _ = node
    }
}

/// A model that hears "What's" in the first stretch of audio, and that all that was said is
/// "What's the weather?" in the second.
private struct HearsAsItsSaid: LiveSpeechTranscriptionModel {
    let modelID = "test/hears"

    func availability() async -> SpeechModelAvailability { .ready }
    func languages() async -> LanguageSupport { .unlisted }

    func transcribe(live audio: AsyncStream<AudioChunk>, options: TranscriptionOptions)
        -> AsyncThrowingStream<TranscriptionEvent, any Error>
    {
        AsyncThrowingStream { continuation in
            let work = Task {
                let turn = AnySpeechModel.TurnID("1")
                var stretches = 0
                for await _ in audio {
                    stretches += 1
                    continuation.yield(stretches == 1 ? .partial(turn, "What's") : .final(turn, "What's the weather?"))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

/// A model that answers with the last thing it was told.
private struct AnswersWhatItsTold: ModelEndpoint {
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

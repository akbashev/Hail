import AnyLanguageModel
import AnySpeechModel
import DistributedCluster
import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation
public import HailCore
import ScopedEffect
import Synchronization
import Testing
import VirtualActors

@testable import HailAgentRuntime

/// An agent given audio hears it as its turn opens, and speaks a reply that says it's spoken.
@Suite("Agent speech", .serialized)
struct AgentSpeechTests {
    let note = AudioRecording(data: Data("voice note".utf8), format: .ogg, reference: AudioReference(rawValue: "telegram:file-7"))

    @Test("a recording is heard first, and the model reads what was said")
    func aRecordingIsHeardFirst() async throws {
        try await withSpeakingAgent { agent, system, said in
            let updates = try await Self.stream(note, to: agent, on: system)
            #expect(said.prompts.last?.contains("Remind me at five") == true)
            guard case .heard(.final(let heard), _) = updates.first else {
                Issue.record("The turn didn't open by hearing: \(updates)")
                return
            }
            #expect(heard == Heard(transcript: "Remind me at five", audio: AudioReference(rawValue: "telegram:file-7")))
            // The history keeps what was said, and where the audio is: not the audio.
            let received = try #require(try await agent.history().closed.last?.input.content)
            #expect(received == GeneratedContent(properties: ["heard": "Remind me at five", "audio": "telegram:file-7"]))
        }
    }

    @Test("a reply that says it's spoken is spoken to whoever streams the turn, sentence by sentence")
    func aSpokenReplyIsSpoken() async throws {
        try await withSpeakingAgent { agent, system, said in
            let updates = try await Self.stream(note, to: agent, on: system)
            let spoken = updates.compactMap { update -> String? in
                guard case .spoken(let audio, let sentence, _) = update else { return nil }
                #expect(audio.sampleRate == 24_000 && !audio.samples.isEmpty)
                return sentence
            }
            #expect(spoken == ["Sure.", "I'll remind you at five."])
            // Spoken within the run: before it completes.
            let completed = try #require(updates.firstIndex { if case .runCompleted = $0 { true } else { false } })
            let lastSpoken = try #require(updates.lastIndex { if case .spoken = $0 { true } else { false } })
            #expect(lastSpoken < completed)
        }
    }

    @Test("respond gives back the reply, and speaks none")
    func respondDoesntSpeak() async throws {
        try await withSpeakingAgent { agent, _, said in
            let reply: String = try await agent.respond(note)
            #expect(reply == "Sure. I'll remind you at five.")
            #expect(said.spokenTexts.isEmpty)
        }
    }

    @Test("live audio is heard as it comes: the words so far, then what was said")
    func liveAudioIsHeardAsItComes() async throws {
        try await withSpeakingAgent { agent, system, said in
            let (audio, microphone) = AsyncStream<SpokenAudio>.makeStream()
            for _ in 0..<3 { microphone.yield(SpokenAudio(samples: [0.1, 0.2], sampleRate: 16_000)) }
            microphone.finish()
            let live = LiveAudio(source: LiveAudioSource(actorSystem: system, audio: audio))
            let updates = try await Self.stream(live, to: agent, on: system)
            let heard = updates.compactMap { update -> HeardEvent? in
                guard case .heard(let event, _) = update else { return nil }
                return event
            }
            #expect(heard == [.partial("Remind"), .partial("Remind me at"), .final(Heard(transcript: "Remind me at five", audio: nil))])
            #expect(said.prompts.last?.contains("Remind me at five") == true)
        }
    }

    @Test("a reply the model chooses to speak or write says which it is")
    func aReplySaysWhetherItsSpoken() {
        #expect(SpeakOrWrite.speak("Sure.").speech == .say("Sure."))
        #expect(SpeakOrWrite.write("```swift\nlet x = 1\n```").speech == .silent)
    }

    // MARK: - A node with a speaking agent

    func withSpeakingAgent(_ body: (Agent, ClusterSystem, Said) async throws -> Void) async throws {
        let said = Said()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "agent-speech-\(UUID().uuidString)")
        let store = MemoryEventStore()
        let system = await ClusterSystem("agent-speech") {
            $0.bindPort = Int.random(in: 30_000...40_000)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin { _ in store })
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: Self.runtime(said: said, workspace: workspace))
        }
        defer { _ = try? system.shutdown() }
        let node = await VirtualNode(actorSystem: system)
        system.cluster.join(endpoint: system.cluster.endpoint)
        try await system.cluster.joined(within: .seconds(30))
        let agent = try await system.agent(AgentID(role: Role("listener"), contextID: AgentContextID("speech-\(UUID().uuidString)")))
        try await body(agent, system, said)
        _ = node
    }

    static func runtime(said: Said, workspace: URL) -> AgentRuntimePlugin {
        try! AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            modelEndpointProvider: { _, _ in Answers(said: said) },
            speechModelProvider: { request, _ in
                switch request.role {
                case .hearing: FakeHearing()
                case .voice: FakeVoice(said: said)
                }
            },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in
                ModelConfiguration(
                    model: try AgentModel("test/model"), hearing: try AgentModel("test/hearing"), voice: try AgentModel("test/voice"))
            }
        )
    }

    /// The turn's updates, in order, from opening to its end.
    static func stream<Input: ConvertibleToGeneratedContent & Codable & Sendable>(
        _ input: Input, to agent: Agent, on system: ClusterSystem
    ) async throws -> [AgentRunEvent<String>] {
        let stream = AgentStream<String>(actorSystem: system)
        let collected = Task {
            var events: [AgentRunEvent<String>] = []
            for await update in stream.updates { events.append(update.event) }
            return events
        }
        try await stream.send(input, to: agent)
        stream.finish()
        return await collected.value
    }
}

// MARK: - Fakes

/// What the fakes were asked: the prompts the model read, and the text the voice spoke.
final class Said: Sendable {
    private let prompt = Mutex<[String]>([])
    private let spoken = Mutex<[String]>([])

    func read(_ text: String) { prompt.withLock { $0.append(text) } }
    func spoke(_ text: String) { spoken.withLock { $0.append(text) } }
    var prompts: [String] { prompt.withLock { $0 } }
    var spokenTexts: [String] { spoken.withLock { $0 } }
}

/// A model that reads its request and answers that it'll do it.
private final class Answers: ModelEndpoint, Sendable {
    let model = "test/model"
    let effectiveContextWindow: Int? = 16_384
    let said: Said

    init(said: Said) { self.said = said }

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        // What the model reads of its prompts: their text, and their structured content as JSON.
        let read = request.entries.flatMap { entry -> [AnyLanguageModel.Transcript.Segment] in
            guard case .prompt(let prompt) = entry else { return [] }
            return prompt.segments
        }
        .map { segment -> String in
            switch segment {
            case .text(let text): text.content
            case .structure(let structure): structure.content.jsonString
            default: ""
            }
        }
        said.read(read.joined(separator: "\n"))
        return AsyncStream { continuation in
            continuation.yield(.generated(try! Output(GeneratedContent("Sure. I'll remind you at five."))))
            continuation.finish()
        }
    }
}

/// Hears "Remind me at five" in any audio: recorded, or live, word by word.
private struct FakeHearing: SpeechTranscriptionModel, LiveSpeechTranscriptionModel {
    var modelID: String { "test/hearing" }
    func availability() async -> SpeechModelAvailability { .ready }
    func languages() async -> LanguageSupport { .unlisted }

    func transcribe(_ audio: AudioInput, options: TranscriptionOptions) async throws -> AnySpeechModel.Transcript {
        AnySpeechModel.Transcript(text: "Remind me at five")
    }

    func transcribe(live audio: AsyncStream<AudioChunk>, options: TranscriptionOptions) -> AsyncThrowingStream<TranscriptionEvent, any Error> {
        AsyncThrowingStream { continuation in
            Task {
                for await _ in audio {}
                continuation.yield(.partial(TurnID("1"), "Remind"))
                continuation.yield(.partial(TurnID("1"), "Remind me at"))
                continuation.yield(.final(TurnID("1"), "Remind me at five"))
                continuation.finish()
            }
        }
    }
}

/// Speaks each sentence as a short tone, and remembers what it said.
private struct FakeVoice: SpeechSynthesisModel {
    let said: Said
    var modelID: String { "test/voice" }
    func availability() async -> SpeechModelAvailability { .ready }
    func languages() async -> LanguageSupport { .unlisted }
    func voices() async throws -> [Voice] { [] }

    func synthesize(_ utterance: Utterance) -> AsyncThrowingStream<AudioChunk, any Error> {
        said.spoke(utterance.text)
        return AsyncThrowingStream { continuation in
            continuation.yield(AudioChunk(samples: [0.1, -0.1, 0.1], sampleRate: try! SampleRate(hertz: 24_000)))
            continuation.finish()
        }
    }
}

/// A reply in these tests is said aloud, all of it.
extension String: Speakable {
    public var speech: Speech { .say(self) }
}

/// A reply the model chooses to speak or write, as the docs show it.
@Generable
enum SpeakOrWrite: Speakable {
    case speak(String)
    case write(String)

    var speech: Speech {
        switch self {
        case .speak(let text): .say(text)
        case .write: .silent
        }
    }
}

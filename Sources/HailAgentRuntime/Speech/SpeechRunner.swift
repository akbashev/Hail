public import AnySpeechModel
public import Distributed
public import DistributedCluster
public import HailCore
import HailModelRuntime
public import VirtualActors

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

extension NodeTag {
    /// A node with Apple's speech: its voices and its recognizers.
    public static let appleSpeech: NodeTag = "apple-speech"
    /// A node that speaks with Kokoro and Supertonic on the device.
    public static let onDeviceVoices: NodeTag = "on-device-voices"
    /// A node that hears with Parakeet and Qwen3-ASR on the device.
    public static let onDeviceRecognizers: NodeTag = "on-device-recognizers"
}

extension AgentModelProvider {
    /// Apple's speech: `apple/en_US` hears English, `apple/default` speaks with the system's voice.
    public static let apple = Self(rawValue: "apple")
    /// Kokoro on the device: `kokoro/en`.
    public static let kokoro = Self(rawValue: "kokoro")
    /// Supertonic on the device: `supertonic/de`.
    public static let supertonic = Self(rawValue: "supertonic")
    /// Parakeet on the device: `parakeet/v3`.
    public static let parakeet = Self(rawValue: "parakeet")
    /// Qwen3-ASR on the device: `qwen/small`.
    public static let qwen = Self(rawValue: "qwen")
}

/// What an agent does with a speech model.
public enum SpeechRole: String, Codable, Sendable {
    /// Hears what it's given: speech into text.
    case hearing
    /// Speaks its replies: text into speech.
    case voice
}

/// What a host gives a speech model it makes itself: which, for what, and for whom.
public struct SpeechModelRequest: Sendable {
    public let model: AgentModel
    public let role: SpeechRole
    public let agentID: AgentID
}

/// A speech model a node prepares as it starts, when it can run it: downloaded if it isn't on the
/// node, and loaded, so the first voice message doesn't wait for it.
public struct SpeechPreparation: Sendable, Hashable {
    public let model: AgentModel
    public let role: SpeechRole

    public init(_ model: AgentModel, as role: SpeechRole) {
        self.model = model
        self.role = role
    }
}

/// The speech model the host makes for a request, on the node that runs it: `nil` for Hail's own.
public typealias SpeechModelProvider =
    @Sendable (_ request: SpeechModelRequest, _ actorSystem: ClusterSystem) async throws -> (any SpeechModel)?

/// Which speech model of which agent a runner runs.
package struct SpeechTarget: Codable, Sendable, Equatable {
    package let model: AgentModel
    package let role: SpeechRole
    package let agentID: AgentID
}

/// Why a runner couldn't hear or speak, as it crosses back.
package enum SpeechRunnerFailure: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    /// The model isn't one that hears, or speaks, as it's asked to.
    case wrongKind(String)
    /// The model can't be made here: a provider this node doesn't have, or a key it isn't given.
    case notConfigured(String)
    /// It went wrong while it ran.
    case failed(String)

    package var description: String {
        switch self {
        case .wrongKind(let reason), .notConfigured(let reason), .failed(let reason): reason
        }
    }
}

/// Which nodes a speech model can run on, from its provider.
enum SpeechNodes {
    case anyNode
    case appleSpeech
    case onDeviceVoices
    case onDeviceRecognizers

    init(_ provider: AgentModelProvider) {
        switch provider {
        case .apple: self = .appleSpeech
        case .kokoro, .supertonic: self = .onDeviceVoices
        case .parakeet, .qwen: self = .onDeviceRecognizers
        default: self = .anyNode
        }
    }

    var tag: NodeTag? {
        switch self {
        case .anyNode: nil
        case .appleSpeech: .appleSpeech
        case .onDeviceVoices: .onDeviceVoices
        case .onDeviceRecognizers: .onDeviceRecognizers
        }
    }
}

// MARK: - Runners

/// Runs an agent's speech models, on any node: OpenAI's and servers that copy its audio API.
@VirtualActor
package distributed actor SpeechRunner {
    package typealias ActorSystem = ClusterSystem

    distributed func hear(_ recording: AudioRecording, for target: SpeechTarget) async throws -> String {
        try await RunningSpeech.hear(recording, for: target, on: actorSystem)
    }

    distributed func listen(to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection)
        async throws -> String
    {
        try await RunningSpeech.listen(to: source, for: target, through: hearing, on: actorSystem)
    }

    distributed func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection) async throws {
        try await RunningSpeech.speak(text, for: target, through: connection, on: actorSystem)
    }
}

/// ``SpeechRunner`` on a node with Apple's speech.
@VirtualActor
package distributed actor AppleSpeechRunner {
    package typealias ActorSystem = ClusterSystem

    package static var placement: Placement { .require([.appleSpeech]) }

    distributed func hear(_ recording: AudioRecording, for target: SpeechTarget) async throws -> String {
        try await RunningSpeech.hear(recording, for: target, on: actorSystem)
    }

    distributed func listen(to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection)
        async throws -> String
    {
        try await RunningSpeech.listen(to: source, for: target, through: hearing, on: actorSystem)
    }

    distributed func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection) async throws {
        try await RunningSpeech.speak(text, for: target, through: connection, on: actorSystem)
    }
}

/// ``SpeechRunner`` on a node that speaks with Kokoro and Supertonic.
@VirtualActor
package distributed actor OnDeviceVoiceRunner {
    package typealias ActorSystem = ClusterSystem

    package static var placement: Placement { .require([.onDeviceVoices]) }

    distributed func hear(_ recording: AudioRecording, for target: SpeechTarget) async throws -> String {
        try await RunningSpeech.hear(recording, for: target, on: actorSystem)
    }

    distributed func listen(to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection)
        async throws -> String
    {
        try await RunningSpeech.listen(to: source, for: target, through: hearing, on: actorSystem)
    }

    distributed func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection) async throws {
        try await RunningSpeech.speak(text, for: target, through: connection, on: actorSystem)
    }
}

/// ``SpeechRunner`` on a node that hears with Parakeet and Qwen3-ASR.
@VirtualActor
package distributed actor OnDeviceRecognizerRunner {
    package typealias ActorSystem = ClusterSystem

    package static var placement: Placement { .require([.onDeviceRecognizers]) }

    distributed func hear(_ recording: AudioRecording, for target: SpeechTarget) async throws -> String {
        try await RunningSpeech.hear(recording, for: target, on: actorSystem)
    }

    distributed func listen(to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection)
        async throws -> String
    {
        try await RunningSpeech.listen(to: source, for: target, through: hearing, on: actorSystem)
    }

    distributed func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection) async throws {
        try await RunningSpeech.speak(text, for: target, through: connection, on: actorSystem)
    }
}

/// An agent's speech runner for one of its speech models: the one that model's provider can run on.
enum Speaking: Sendable {
    case anyNode(SpeechRunner)
    case appleSpeech(AppleSpeechRunner)
    case onDeviceVoices(OnDeviceVoiceRunner)
    case onDeviceRecognizers(OnDeviceRecognizerRunner)

    /// The runner of `agentID` for `model`: one for each agent and kind of node, so an agent's
    /// speech goes to one node, and agents' spread over every node that can take it.
    static func runner(for model: AgentModel, of agentID: AgentID, on system: ClusterSystem) async throws -> Speaking {
        func id(_ kind: String) -> VirtualActorID {
            VirtualActorID(rawValue: "speech-runner/\(kind)/\(agentID.rawValue)")
        }
        return switch SpeechNodes(model.provider) {
        case .anyNode:
            .anyNode(try await system.virtualActors.getActor(identifiedBy: id("any-node"), dependency: SpeechRunner.None()))
        case .appleSpeech:
            .appleSpeech(
                try await system.virtualActors.getActor(identifiedBy: id("apple-speech"), dependency: AppleSpeechRunner.None()))
        case .onDeviceVoices:
            .onDeviceVoices(
                try await system.virtualActors.getActor(
                    identifiedBy: id("on-device-voices"), dependency: OnDeviceVoiceRunner.None()))
        case .onDeviceRecognizers:
            .onDeviceRecognizers(
                try await system.virtualActors.getActor(
                    identifiedBy: id("on-device-recognizers"), dependency: OnDeviceRecognizerRunner.None()))
        }
    }

    func hear(_ recording: AudioRecording, for target: SpeechTarget) async throws -> String {
        switch self {
        case .anyNode(let runner): try await runner.hear(recording, for: target)
        case .appleSpeech(let runner): try await runner.hear(recording, for: target)
        case .onDeviceVoices(let runner): try await runner.hear(recording, for: target)
        case .onDeviceRecognizers(let runner): try await runner.hear(recording, for: target)
        }
    }

    func listen(to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection) async throws
        -> String
    {
        switch self {
        case .anyNode(let runner): try await runner.listen(to: source, for: target, through: hearing)
        case .appleSpeech(let runner): try await runner.listen(to: source, for: target, through: hearing)
        case .onDeviceVoices(let runner): try await runner.listen(to: source, for: target, through: hearing)
        case .onDeviceRecognizers(let runner): try await runner.listen(to: source, for: target, through: hearing)
        }
    }

    func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection) async throws {
        switch self {
        case .anyNode(let runner): try await runner.speak(text, for: target, through: connection)
        case .appleSpeech(let runner): try await runner.speak(text, for: target, through: connection)
        case .onDeviceVoices(let runner): try await runner.speak(text, for: target, through: connection)
        case .onDeviceRecognizers(let runner): try await runner.speak(text, for: target, through: connection)
        }
    }
}

// MARK: - Running

/// What every speech runner does, wherever it's placed: makes the model on its node, and runs it.
enum RunningSpeech {
    static func hear(_ recording: AudioRecording, for target: SpeechTarget, on system: ClusterSystem) async throws
        -> String
    {
        let model = try await transcription(for: target, on: system)
        do {
            return try await model.transcribe(.encoded(recording.data, AudioFileType(recording.format)), options: TranscriptionOptions())
                .text
        } catch {
            throw SpeechRunnerFailure.failed(String(describing: error))
        }
    }

    /// What's said while it's said: the words so far go back through `hearing` as they come, and
    /// what was said is the answer once they stop. A model that hears only recordings hears it all
    /// once they've stopped.
    static func listen(
        to source: LiveAudioSource, for target: SpeechTarget, through hearing: HearingConnection, on system: ClusterSystem
    ) async throws -> String {
        let model = try await system.agentRuntime.speechModel(for: target)
        // Their audio, pulled from their node as it comes; a stretch that isn't audio ends it.
        let audio = AsyncStream<AudioChunk> { continuation in
            let pulling = Task {
                while let next = try? await source.nextAudio(),
                    let rate = try? SampleRate(hertz: next.sampleRate)
                {
                    continuation.yield(AudioChunk(samples: next.samples, sampleRate: rate))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in pulling.cancel() }
        }
        do {
            switch model {
            case let live as any LiveSpeechTranscriptionModel:
                var said = LiveTranscript()
                for try await event in live.transcribe(live: audio, options: TranscriptionOptions()) {
                    said.apply(event)
                    switch event {
                    case .partial: try await hearing.partial(said.text)
                    case .final, .failed: break
                    }
                }
                return said.text
            case let recorded as any SpeechTranscriptionModel:
                var chunks: [AudioChunk] = []
                for await chunk in audio { chunks.append(chunk) }
                guard !chunks.isEmpty else { return "" }
                return try await recorded.transcribe(.audio(try AudioChunk.joined(chunks)), options: TranscriptionOptions()).text
            default:
                throw SpeechRunnerFailure.wrongKind("\(target.model) doesn't hear.")
            }
        } catch let failure as SpeechRunnerFailure {
            throw failure
        } catch {
            throw SpeechRunnerFailure.failed(String(describing: error))
        }
    }

    /// `text` spoken, each piece sent back through `connection` with the sentence it speaks.
    static func speak(_ text: String, for target: SpeechTarget, through connection: SpeechConnection, on system: ClusterSystem)
        async throws
    {
        let model = try await synthesis(for: target, on: system)
        let voice: Voice.ID? =
            switch target.model.provider {
            case .apple where target.model.id.rawValue != "default": Voice.ID(rawValue: target.model.id.rawValue)
            default: nil
            }
        do {
            for try await piece in SpeechSynthesisSession(model: model, voice: voice).speakSentences(text) {
                try await connection.spoken(
                    SpokenAudio(samples: piece.audio.samples, sampleRate: piece.audio.sampleRate.hertz), sentence: piece.sentence)
            }
        } catch {
            throw SpeechRunnerFailure.failed(String(describing: error))
        }
    }

    private static func transcription(for target: SpeechTarget, on system: ClusterSystem) async throws
        -> any SpeechTranscriptionModel
    {
        switch try await system.agentRuntime.speechModel(for: target) {
        case let model as any SpeechTranscriptionModel: model
        default: throw SpeechRunnerFailure.wrongKind("\(target.model) doesn't hear.")
        }
    }

    private static func synthesis(for target: SpeechTarget, on system: ClusterSystem) async throws -> any SpeechSynthesisModel {
        switch try await system.agentRuntime.speechModel(for: target) {
        case let model as any SpeechSynthesisModel: model
        default: throw SpeechRunnerFailure.wrongKind("\(target.model) doesn't speak.")
        }
    }
}

extension AudioFileType {
    init(_ format: AudioRecording.Format) {
        self =
            switch format {
            case .wav: .wav
            case .mp3: .mp3
            case .m4a: .m4a
            case .flac: .flac
            case .ogg: .ogg
            case .webm: .webm
            case .mp4: .mp4
            case .caf: .caf
            case .aiff: .aiff
            }
    }
}

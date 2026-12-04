public import AnyLanguageModel
public import Distributed
public import DistributedCluster
public import HailCore

/// Someone speaking, live, as an agent is given them: a source of their audio on the host's node,
/// which the agent's hearing pulls from wherever it runs. Give it to `respond` or `stream` like any
/// other input; the turn answers what they said once they've stopped, and whoever streams it sees
/// their words as they come.
public struct LiveAudio: ConvertibleToGeneratedContent, Codable, Sendable {
    public let source: LiveAudioSource
    /// Where the audio is kept, as the host names it, if it keeps it: the history keeps this.
    public let reference: AudioReference?

    public init(source: LiveAudioSource, reference: AudioReference? = nil) {
        self.source = source
        self.reference = reference
    }

    /// What it reads as before it's heard: only that there's audio. An agent hears it first.
    public var generatedContent: GeneratedContent {
        GeneratedContent(properties: ["audio": reference?.rawValue ?? "live"])
    }
}

/// The audio of someone speaking, on the host's node, as it comes: made with their audio, such as
/// a microphone's, which ends when they stop.
public distributed actor LiveAudioSource {
    public typealias ActorSystem = ClusterSystem

    private let audio: Pulled

    public init(actorSystem: ClusterSystem, audio: AsyncStream<SpokenAudio>) {
        self.actorSystem = actorSystem
        self.audio = Pulled(audio)
    }

    /// Their next stretch of audio: `nil` once they've stopped.
    distributed func nextAudio() async -> SpokenAudio? {
        await audio.next()
    }

    /// The one way through their audio. A stream has one reader, and here it's the runner, which
    /// asks for one stretch at a time and waits for it before asking again, so its iterator is only
    /// ever advanced by one call at a time.
    private final class Pulled: @unchecked Sendable {
        private var iterator: AsyncStream<SpokenAudio>.Iterator

        init(_ audio: AsyncStream<SpokenAudio>) {
            iterator = audio.makeAsyncIterator()
        }

        func next() async -> SpokenAudio? {
            await iterator.next()
        }
    }
}

/// What an agent's hearing hears on another node, on its way back to the turn: its words so far.
package distributed actor HearingConnection {
    package typealias ActorSystem = ClusterSystem

    private let heard: @Sendable (HeardEvent) async -> Void

    init(actorSystem: ClusterSystem, heard: @escaping @Sendable (HeardEvent) async -> Void) {
        self.actorSystem = actorSystem
        self.heard = heard
    }

    distributed func partial(_ text: String) async {
        await heard(.partial(text))
    }
}

/// What an agent's voice says on another node, on its way back to the turn: each piece of audio,
/// with the sentence it speaks.
package distributed actor SpeechConnection {
    package typealias ActorSystem = ClusterSystem

    private let spoken: @Sendable (SpokenAudio, String) async -> Void

    init(actorSystem: ClusterSystem, spoken: @escaping @Sendable (SpokenAudio, String) async -> Void) {
        self.actorSystem = actorSystem
        self.spoken = spoken
    }

    distributed func spoken(_ audio: SpokenAudio, sentence: String) async {
        await spoken(audio, sentence)
    }
}

import AnyLanguageModel
import AnySpeechModel
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import HailModelRuntime
import Synchronization
import Testing

/// Fake speech models for tests: any-speech-model's own contracts, as a host hands them to Hail.

/// A model that hears `saying` in anything, or can't be reached when there's nothing to say.
final class Hears: SpeechTranscriptionModel, Sendable {
    struct Unreachable: Error {}

    let modelID = "test/hears"
    private let saying: String?
    private let heard = Mutex<[AudioInput]>([])

    init(saying: String?) {
        self.saying = saying
    }

    var given: [AudioInput] { heard.withLock { $0 } }
    var asked: Int { heard.withLock { $0.count } }

    func availability() async -> SpeechModelAvailability { .ready }
    func languages() async -> LanguageSupport { .unlisted }

    func transcribe(_ audio: AudioInput, options: TranscriptionOptions) async throws -> AnySpeechModel.Transcript {
        heard.withLock { $0.append(audio) }
        guard let saying else { throw Unreachable() }
        return AnySpeechModel.Transcript(text: saying)
    }
}

/// A model that says each thing it's asked as one `chunk`, keeping what it was asked to say.
final class Talks: SpeechSynthesisModel, Sendable {
    let modelID = "test/talks"
    private let chunk: AudioChunk
    private let asked = Mutex<[String]>([])

    init(chunk: AudioChunk) {
        self.chunk = chunk
    }

    var said: [String] { asked.withLock { $0 } }

    func availability() async -> SpeechModelAvailability { .ready }
    func languages() async -> LanguageSupport { .unlisted }
    func voices() async throws -> [Voice] { [] }

    func synthesize(_ utterance: Utterance) -> AsyncThrowingStream<AudioChunk, any Error> {
        asked.withLock { $0.append(utterance.text) }
        let chunk = chunk
        return AsyncThrowingStream { continuation in
            continuation.yield(chunk)
            continuation.finish()
        }
    }
}

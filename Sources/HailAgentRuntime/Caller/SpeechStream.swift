public import AnyLanguageModel
public import AnySpeechModel
public import HailCore
import HailModelRuntime

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

extension Agent {
    /// Its response to someone speaking, given as their audio arrives, such as what a microphone
    /// gives: one message of sound, which says its rate as it starts, takes each stretch as a
    /// chunk, and ends when `speech` does. Sound at another rate is another message.
    public nonisolated func streamResponse<Speech: AsyncSequence & Sendable, Output>(
        to speech: Speech,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Speech.Element == AudioChunk,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        let messages = AsyncStream<HailCore.Message> { continuation in
            let work = Task {
                var rate: AnySpeechModel.SampleRate?
                var sound: AsyncStream<Data>.Continuation?
                do {
                    for try await stretch in speech where !stretch.samples.isEmpty {
                        guard let bytes = (try? Media<AudioFormat>(stretch))?.source.data else { break }
                        if rate != stretch.sampleRate {
                            sound?.finish()
                            let (chunks, giving) = AsyncStream.makeStream(of: Data.self)
                            let type = MediaType(rawValue: "audio/pcm;rate=\(stretch.sampleRate.hertz)")
                            continuation.yield(HailCore.Message(.bytes(of: type), chunks))
                            (rate, sound) = (stretch.sampleRate, giving)
                        }
                        sound?.yield(bytes)
                    }
                } catch {
                    // What stopped giving audio has said all it will.
                }
                sound?.finish()
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
        return streamResponse(to: messages, generating: type)
    }
}

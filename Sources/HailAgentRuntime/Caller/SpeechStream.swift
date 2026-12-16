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
    /// gives: given to it frame by frame, as bytes of sound, the first frame saying their rate and
    /// the last coming when `speech` ends.
    public nonisolated func streamResponse<Speech: AsyncSequence & Sendable, Output>(
        to speech: Speech,
        generating type: Output.Type = Output.self
    ) -> ResponseStream<Output>
    where
        Speech.Element == AudioChunk,
        Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable
    {
        let frames = AsyncStream<Frame> { continuation in
            let work = Task {
                var rate: AnySpeechModel.SampleRate?
                do {
                    for try await stretch in speech where !stretch.samples.isEmpty {
                        guard let bytes = (try? Media<AudioFormat>(stretch))?.source.data else { break }
                        // A stretch at another rate is another message: the last one ends.
                        if rate == stretch.sampleRate {
                            continuation.yield(.continuation(bytes, final: false))
                        } else {
                            if rate != nil { continuation.yield(.continuation(Data(), final: true)) }
                            let type = MediaType(rawValue: "audio/pcm;rate=\(stretch.sampleRate.hertz)")
                            continuation.yield(.bytes(bytes, of: type, final: false))
                            rate = stretch.sampleRate
                        }
                    }
                } catch {
                    // What stopped giving audio has said all it will.
                }
                if rate != nil { continuation.yield(.continuation(Data(), final: true)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
        return streamResponse(to: frames, generating: type)
    }
}

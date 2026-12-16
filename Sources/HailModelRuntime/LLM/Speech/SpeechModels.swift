package import AnyLanguageModel
public import AnySpeechModel
public import HailCore
import HTTPTypes

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

extension AudioInput {
    /// `audio` as a model that hears takes it: a file's bytes by its kind, or raw samples, mixed
    /// down to one channel. Audio at a URL is fetched first, with `transport`.
    package init(
        _ audio: Media<AudioFormat>, fetchingWith transport: any AnyLanguageModel.HTTPTransport = makeDefaultTransport()
    ) async throws {
        let data: Data
        switch audio.source.kind {
        case .data(let given): data = given
        case .url(let url) where url.isFileURL:
            // A file where the model runs is read as it is.
            self = .file(url)
            return
        case .url(let url):
            data = try await transport.send(request: HTTPRequest(method: .get, url: url), body: nil, timeout: nil) {
                response, body in
                let data = try await body.collect()
                guard response.status.kind == .successful else {
                    throw HTTPTransportError(kind: .httpError, response: response, body: data)
                }
                return data
            }
        }
        switch audio.format {
        case .wav: self = .encoded(data, .wav)
        case .mp3: self = .encoded(data, .mp3)
        case .m4a: self = .encoded(data, .m4a)
        case .flac: self = .encoded(data, .flac)
        case .ogg: self = .encoded(data, .ogg)
        case .webm: self = .encoded(data, .webm)
        case .pcm16(let rate, let channels):
            let samples = data.withUnsafeBytes { bytes in
                bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / Float(Int16.max) }
            }
            let mono = stride(from: 0, to: samples.count - samples.count % channels.count, by: channels.count).map {
                samples[$0..<$0 + channels.count].reduce(0, +) / Float(channels.count)
            }
            self = .audio(AudioChunk(samples: mono, sampleRate: try AnySpeechModel.SampleRate(hertz: rate.hertz)))
        }
    }
}

extension Media where Format == AudioFormat {
    /// A piece of audio a model that talks made, as Hail carries it: raw samples, one channel.
    package init(_ chunk: AudioChunk) throws {
        var data = Data(capacity: chunk.samples.count * 2)
        for sample in chunk.samples {
            let clipped = Int16(max(-1, min(1, sample)) * Float(Int16.max))
            withUnsafeBytes(of: clipped.littleEndian) { data.append(contentsOf: $0) }
        }
        self.init(
            .pcm16(sampleRate: try HailCore.SampleRate(chunk.sampleRate.hertz), channels: try Channels(1)), .data(data))
    }
}

extension AudioChunk {
    /// A piece of live audio as Hail carries it, as a model that hears takes it: raw samples, mixed
    /// down to one channel. None for audio that isn't raw samples in hand.
    package init?(_ piece: Media<AudioFormat>) {
        guard let data = piece.source.data, case .pcm16(let rate, let channels) = piece.format,
            let sampleRate = try? AnySpeechModel.SampleRate(hertz: rate.hertz)
        else { return nil }
        let samples = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / Float(Int16.max) }
        }
        let mono = stride(from: 0, to: samples.count - samples.count % channels.count, by: channels.count).map {
            samples[$0..<$0 + channels.count].reduce(0, +) / Float(channels.count)
        }
        self.init(samples: mono, sampleRate: sampleRate)
    }
}


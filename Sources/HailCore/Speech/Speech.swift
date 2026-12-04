public import AnyLanguageModel

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// Recorded audio given to an agent, like any other input: a voice note, a recording. The agent
/// hears it as its turn opens, with what it hears with, and the model reads what was said.
public struct AudioRecording: ConvertibleToGeneratedContent, Codable, Sendable, Equatable {
    /// How its bytes are encoded, as a file's extension names it.
    public enum Format: String, Codable, Sendable, CaseIterable {
        case wav, mp3, m4a, flac, ogg, webm, mp4, caf, aiff
    }

    public let data: Data
    public let format: Format
    /// Where the audio is, as the host names it: the agent's history keeps this, not the audio.
    public let reference: AudioReference?

    public init(data: Data, format: Format, reference: AudioReference? = nil) {
        self.data = data
        self.format = format
        self.reference = reference
    }

    /// What it reads as before it's heard: only that there's audio. An agent hears it first.
    public var generatedContent: GeneratedContent {
        GeneratedContent(properties: ["audio": reference?.rawValue ?? "recording"])
    }
}

/// Where audio an agent heard is, as its host names it, such as an attachment's id: the agent keeps
/// the reference, never the audio.
public struct AudioReference: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Audio an agent heard: what was said, and where the audio is.
public struct Heard: Codable, Sendable, Equatable {
    public let transcript: String
    public let audio: AudioReference?

    public init(transcript: String, audio: AudioReference?) {
        self.transcript = transcript
        self.audio = audio
    }

    /// What the model reads, and the history keeps: what was said, and where the audio is when the
    /// host names it.
    public var content: GeneratedContent {
        switch audio {
        case .none: GeneratedContent(transcript)
        case .some(let reference): GeneratedContent(properties: ["heard": transcript, "audio": reference.rawValue])
        }
    }
}

/// What an agent hears while someone is still speaking: their words so far, which change, then
/// what they said.
public enum HeardEvent: Codable, Sendable, Equatable {
    /// The words so far: each replaces the one before.
    case partial(String)
    /// What they said, once they've finished: what the turn answers.
    case final(Heard)
}

/// Mono 16-bit audio at one rate: someone's speech on its way to an agent, or an agent's on its way
/// back.
public struct SpokenAudio: Codable, Sendable, Equatable {
    /// The samples, signed 16-bit little-endian.
    public let pcm16: Data
    public let sampleRate: Int

    public init(pcm16: Data, sampleRate: Int) {
        self.pcm16 = pcm16
        self.sampleRate = sampleRate
    }

    /// Samples in -1...1, as 16-bit audio.
    public init(samples: [Float], sampleRate: Int) {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let value = Int16((max(-1, min(1, sample.isNaN ? 0 : sample)) * 32_767).rounded())
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        self.init(pcm16: data, sampleRate: sampleRate)
    }

    /// The samples as floats in -1...1.
    public var samples: [Float] {
        pcm16.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map {
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_768
            }
        }
    }
}

/// Whether a reply is said aloud, and what of it.
public enum Speech: Sendable, Equatable {
    case say(String)
    case silent
}

/// A reply that says whether it's spoken: the model chooses, in what it generates, such as a reply
/// that's `speak(…)` or `write(…)`, and the reply's type says which is which. An agent with a voice
/// speaks a reply that's `.say`, to whoever streams its turn.
public protocol Speakable {
    var speech: Speech { get }
}

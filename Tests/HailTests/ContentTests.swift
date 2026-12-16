import Foundation
import HailCore
import Testing

/// What's said to an agent, or by it: never nothing, in its parts' order, read back as it was
/// written.
@Suite
struct ContentTests {
    /// A collection that isn't empty keeps its elements in order; an empty one isn't one, made or
    /// read back.
    @Test
    func aNonEmptyCollectionIsNeverEmpty() throws {
        let numbers = NonEmpty<[Int]>(1, 2, 3)
        #expect(Array(numbers) == [1, 2, 3])
        #expect(numbers.first == 1)
        #expect(numbers.last == 3)
        #expect(numbers.map { $0 * 2 }.first == 2)
        #expect(throws: EmptyCollection.self) { try NonEmpty<[Int]>([]) }
        let written = try JSONEncoder().encode(numbers)
        #expect(String(decoding: written, as: UTF8.self) == "[1,2,3]")
        #expect(try JSONDecoder().decode(NonEmpty<[Int]>.self, from: written) == numbers)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(NonEmpty<[Int]>.self, from: Data("[]".utf8)) }
    }

    /// Text that says nothing isn't text; what's said is its parts, in order, read back as written.
    @Test
    func contentIsItsPartsInOrder() throws {
        #expect(throws: EmptyText.self) { try Text(" \n") }
        #expect(throws: EmptyText.self) { try "".content }
        let photo = Media(ImageFormat.jpeg, .url(try #require(URL(string: "https://example.com/photo-1.jpg"))))
        let said = Content(.text(try Text("What's in this?")), .image(photo))
        #expect(said.parts.count == 2)
        #expect(try "What's in this?".content.appending(Content(.image(photo))) == said)
        #expect(try JSONDecoder().decode(Content.self, from: try JSONEncoder().encode(said)) == said)
    }

    /// Raw audio's rate and channels are some.
    @Test
    func rawAudioHasSomeRateAndChannels() throws {
        #expect(throws: NotPositive.self) { try SampleRate(0) }
        #expect(throws: NotPositive.self) { try Channels(-1) }
        let format = AudioFormat.pcm16(sampleRate: try SampleRate(16_000), channels: try Channels(1))
        #expect(try JSONDecoder().decode(AudioFormat.self, from: try JSONEncoder().encode(format)) == format)
    }
}

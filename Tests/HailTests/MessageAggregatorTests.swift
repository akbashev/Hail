import AnyLanguageModel
import Foundation
import HailCore
import Testing

@testable import HailAgentRuntime

/// Frames put together into messages, each by its id.
@Suite("Message aggregator")
struct MessageAggregatorTests {
    private typealias Aggregator = MessageAggregator<String, Int>

    private func whole(_ step: Aggregator.Step) -> Aggregator.Whole? {
        if case .whole(let message, _) = step { message } else { nil }
    }

    @Test("a message starts, takes its chunks, and is whole once it ends: bytes add up")
    func bytesAddUp() throws {
        var incoming = Aggregator()
        let id = InputID()
        let header = Header(MediaType(rawValue: "text/plain"))
        _ = try incoming.take(.start(header), id: id, through: "a", note: 1) { _ in false }
        _ = try incoming.take(.chunk(Data("How are ".utf8)), id: id, through: "a", note: 0) { _ in false }
        _ = try incoming.take(.chunk(Data("you?".utf8)), id: id, through: "a", note: 0) { _ in false }
        let message = try #require(whole(try incoming.take(.end, id: id, through: "a", note: 0) { _ in false }))
        #expect(message.header == header)
        #expect(String(decoding: message.bytes, as: UTF8.self) == "How are you?")
        // Its end given again, as when it's to be taken later, it's whole still: until it's done with.
        #expect(whole(try incoming.take(.end, id: id, through: "a", note: 0) { _ in false })?.bytes == message.bytes)
        incoming.done(id)
        #expect(throws: Aggregator.NotStarted(id: id)) { try incoming.take(.end, id: id, through: "a", note: 0) { _ in false } }
    }

    @Test("content comes in snapshots: each takes the place of the one before")
    func snapshotsReplace() throws {
        var incoming = Aggregator()
        let id = InputID()
        _ = try incoming.take(.start(Header(.content)), id: id, through: "a", note: 1) { _ in false }
        for soFar in ["How", "How are", "How are you?"] {
            let snapshot = try Snapshots().data(try Content(soFar))
            _ = try incoming.take(.chunk(snapshot), id: id, through: "a", note: 0) { _ in false }
        }
        let message = try #require(whole(try incoming.take(.end, id: id, through: "a", note: 0) { _ in false }))
        #expect(try Content(message.bytes, of: .content) == (try Content("How are you?")))
    }

    @Test("messages arrive at the same time, each by its id, and one of another connection isn't taken")
    func messagesInterleave() throws {
        var incoming = Aggregator()
        let (ann, bob) = (InputID(), InputID())
        let text = Header(MediaType(rawValue: "text/plain"))
        _ = try incoming.take(.start(text), id: ann, through: "a", note: 1) { _ in false }
        _ = try incoming.take(.start(text), id: bob, through: "a", note: 2) { _ in false }
        _ = try incoming.take(.chunk(Data("Hi".utf8)), id: ann, through: "a", note: 0) { _ in false }
        _ = try incoming.take(.chunk(Data("Hello".utf8)), id: bob, through: "a", note: 0) { _ in false }
        _ = try incoming.take(.chunk(Data(" there".utf8)), id: ann, through: "a", note: 0) { _ in false }
        // Bob's ends first: it's whole, with its own bytes and the note it started with.
        guard case .whole(let first, let note) = try incoming.take(.end, id: bob, through: "a", note: 0, asItComes: { _ in false })
        else {
            Issue.record("Bob's message isn't whole")
            return
        }
        #expect(String(decoding: first.bytes, as: UTF8.self) == "Hello")
        #expect(note == 2)
        #expect(throws: Aggregator.NotStarted(id: ann)) {
            try incoming.take(.chunk(Data()), id: ann, through: "another", note: 0) { _ in false }
        }
        let second = try #require(whole(try incoming.take(.end, id: ann, through: "a", note: 0) { _ in false }))
        #expect(String(decoding: second.bytes, as: UTF8.self) == "Hi there")
    }

    @Test("what's taken as it comes is given on chunk by chunk, and ends; a closed connection ends it, and abandons what never became whole")
    func takenAsItComes() async throws {
        var incoming = Aggregator()
        let (sound, typed) = (InputID(), InputID())
        guard
            case .started(_, let chunks?) = try incoming.take(
                .start(Header(MediaType(rawValue: "audio/pcm;rate=16000"))), id: sound, through: "a", note: 1,
                asItComes: { $0.type == "audio" })
        else {
            Issue.record("Sound isn't taken as it comes")
            return
        }
        _ = try incoming.take(.chunk(Data([1, 2])), id: sound, through: "a", note: 0) { _ in true }
        _ = try incoming.take(.start(Header(.content)), id: typed, through: "a", note: 7) { _ in false }
        // The connection gives no more: the sound ends, and the message never ended is abandoned.
        #expect(incoming.close("a") == [7])
        var heard: [Data] = []
        for await chunk in chunks { heard.append(chunk) }
        #expect(heard == [Data([1, 2])])
        #expect(incoming[sound] == 1)
    }

    @Test("a frame of a message that never started is refused")
    func noStart() {
        var incoming = Aggregator()
        let id = InputID()
        #expect(throws: Aggregator.NotStarted(id: id)) {
            try incoming.take(.chunk(Data()), id: id, through: "a", note: 0) { _ in false }
        }
    }
}

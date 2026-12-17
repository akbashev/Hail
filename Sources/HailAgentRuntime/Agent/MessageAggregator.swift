import HailCore

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Puts the frames given through connections together into messages, each by its id: a message
/// starts, takes its chunks, and is whole once it ends. One whose chunks are taken as they come,
/// such as sound heard while it's spoken, gives them on as a stream, and only ends.
///
/// Whoever uses it keeps a note with each message, such as the turn it promised for it, and gets
/// the note back with every frame of that message.
struct MessageAggregator<Connection: Hashable & Sendable, Note: Sendable> {
    /// A message that's all there: what it is, and its bytes.
    struct Whole: Sendable {
        let id: InputID
        let header: Header
        let bytes: Data
    }

    /// What a frame made of its message.
    enum Step {
        /// It started. `chunks` is what it's made of, as it comes, for one taken as it comes.
        case started(Note, chunks: AsyncStream<Data>?)
        /// It has more.
        case more(Note)
        /// It's whole: given again, as its end is when it's to be taken later, it's whole still.
        case whole(Whole, Note)
        /// One taken as it comes has ended: nothing more of it comes.
        case ended(Note)
    }

    /// A frame of a message that never started, or one of another connection's.
    struct NotStarted: Error, Equatable, CustomStringConvertible {
        let id: InputID
        var description: String { "A frame of the message \(id.rawValue) came before its start." }
    }

    private enum Body {
        case collecting(Data)
        case whole(Data)
        case flowing(AsyncStream<Data>.Continuation)
    }

    private struct Arriving {
        let connection: Connection
        let header: Header
        var body: Body
        var note: Note
    }

    private var arriving: [InputID: Arriving] = [:]

    /// The note kept with the message `id`, while it's arriving.
    subscript(id: InputID) -> Note? {
        get { arriving[id]?.note }
        set { if let newValue { arriving[id]?.note = newValue } }
    }

    /// `frame`, of the message `id`, given through `connection`: what it made of the message. A
    /// message that starts is kept with `note`, and taken as it comes when `asItComes` says so of
    /// what it is.
    mutating func take(
        _ frame: Frame, id: InputID, through connection: Connection, note: @autoclosure () -> Note,
        asItComes: (MediaType) -> Bool
    ) throws(NotStarted) -> Step {
        switch frame {
        case .start(let header):
            let note = note()
            guard asItComes(header.mediaType) else {
                arriving[id] = Arriving(connection: connection, header: header, body: .collecting(Data()), note: note)
                return .started(note, chunks: nil)
            }
            let (chunks, giving) = AsyncStream.makeStream(of: Data.self)
            arriving[id] = Arriving(connection: connection, header: header, body: .flowing(giving), note: note)
            return .started(note, chunks: chunks)
        case .chunk(let data):
            guard var message = arriving[id], message.connection == connection else { throw NotStarted(id: id) }
            switch message.body {
            case .collecting(let bytes):
                // Content comes in snapshots, each all of it so far; anything else adds up.
                message.body = .collecting(message.header.mediaType.essence == MediaType.content.essence ? data : bytes + data)
                arriving[id] = message
            case .flowing(let giving):
                giving.yield(data)
            case .whole:
                break
            }
            return .more(message.note)
        case .end:
            guard var message = arriving[id], message.connection == connection else { throw NotStarted(id: id) }
            switch message.body {
            case .collecting(let bytes), .whole(let bytes):
                message.body = .whole(bytes)
                arriving[id] = message
                return .whole(Whole(id: id, header: message.header, bytes: bytes), message.note)
            case .flowing(let giving):
                giving.finish()
                return .ended(message.note)
            }
        }
    }

    /// The message `id` is done with: taken, or over.
    mutating func done(_ id: InputID) {
        if case .flowing(let giving)? = arriving[id]?.body { giving.finish() }
        arriving[id] = nil
    }

    /// `connection` gives no more: what was coming as it comes ends, and what never became whole
    /// is abandoned. The notes of the abandoned.
    mutating func close(_ connection: Connection) -> [Note] {
        var abandoned: [Note] = []
        for (id, message) in arriving where message.connection == connection {
            switch message.body {
            case .flowing(let giving): giving.finish()
            case .collecting, .whole:
                abandoned.append(message.note)
                arriving[id] = nil
            }
        }
        return abandoned
    }
}

import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation

/// Events kept in memory, shared by every node of a test: an event already kept at its place in an
/// actor's journal is refused, as a store would.
actor MemoryEventStore: EventStore {
    private struct Kept {
        let id: PersistenceID
        let sequenceNumber: Int64
        let tags: Set<EventTag>
        let data: Data
    }

    private var journal: [Kept] = []

    func persistEvent<Event: Codable & Sendable>(
        _ event: Event, id: PersistenceID, sequenceNumber: Int64, tags: Set<EventTag>
    ) throws {
        guard !journal.contains(where: { $0.id == id && $0.sequenceNumber == sequenceNumber }) else {
            throw DuplicateEvent()
        }
        journal.append(Kept(id: id, sequenceNumber: sequenceNumber, tags: tags, data: try JSONEncoder().encode(event)))
    }

    func eventStream<Event: Codable & Sendable>(id: PersistenceID, fromSequenceNumber: Int64) throws -> EventStream<Event> {
        try envelopes { kept, _ in kept.id == id && kept.sequenceNumber >= fromSequenceNumber }
    }

    func currentEventsByTag<Event: Codable & Sendable>(_ tag: EventTag, after offset: Offset) throws -> EventStream<Event> {
        try envelopes { kept, at in kept.tags.contains(tag) && at > offset }
    }

    private func envelopes<Event: Codable & Sendable>(_ included: (Kept, Offset) -> Bool) throws -> EventStream<Event> {
        let envelopes = try journal.enumerated().compactMap { index, kept -> EventEnvelope<Event>? in
            let offset = Offset(Int64(index + 1))
            guard included(kept, offset) else { return nil }
            return EventEnvelope(
                persistenceID: kept.id, sequenceNumber: kept.sequenceNumber, offset: offset,
                event: try JSONDecoder().decode(Event.self, from: kept.data))
        }
        return AsyncThrowingStream { continuation in
            for envelope in envelopes { continuation.yield(envelope) }
            continuation.finish()
        }
    }

    struct DuplicateEvent: Error {}
}

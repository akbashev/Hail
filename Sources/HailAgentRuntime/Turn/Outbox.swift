import AnyLanguageModel
import HailCore

/// A turn's updates for its caller that haven't gone yet, in the order they came. A partial is the
/// answer so far, so of partials waiting one after another only the newest matters: it takes the
/// place of the one before. Everything else waits as it came.
struct Outbox<Output>: Sendable
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
    private(set) var waiting: [AgentRunUpdate<Output>] = []

    /// `update`, waiting after what came before it.
    mutating func add(_ update: AgentRunUpdate<Output>) {
        if case .modelOutputPartialUpdated = update.event, let last = waiting.last,
            case .modelOutputPartialUpdated = last.event, last.turn == update.turn
        {
            waiting[waiting.count - 1] = update
        } else {
            waiting.append(update)
        }
    }

    /// All that's waiting, to go at once: none waits after.
    mutating func take() -> [AgentRunUpdate<Output>] {
        defer { waiting = [] }
        return waiting
    }
}

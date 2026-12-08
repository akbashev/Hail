import AnyLanguageModel
import HailCore
import Synchronization

/// What a caller learns of the turns it's in, from the updates on its connection: each turn's reply,
/// once the agent is idle after it, and ready for what's next; or what it ended with, if it failed.
final class TurnReplies<Output>: Sendable
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
    /// A turn, as its updates have told: running, with its reply if it has one yet, and who waits
    /// for it; or ended.
    private enum Turn {
        case running(reply: Output?, waiting: [CheckedContinuation<Output, any Error>])
        /// Answered or failed, with the agent not idle yet.
        case finishing(Result<Output, AgentRuntimeError>, waiting: [CheckedContinuation<Output, any Error>])
        case ended(Result<Output, AgentRuntimeError>)
    }

    private let turns = Mutex<[TurnID: Turn]>([:])

    /// `update`, as it came: a turn's reply is kept, how it ended too, and the agent being idle
    /// after it tells whoever waits for it.
    func saw(_ update: AgentRunUpdate<Output>) {
        let ending = turns.withLock { turns -> ([CheckedContinuation<Output, any Error>], Result<Output, AgentRuntimeError>)? in
            switch (turns[update.turn] ?? .running(reply: nil, waiting: []), update.event) {
            case (.running(_, let waiting), .responseRecorded(let content, _)):
                turns[update.turn] = .running(reply: content, waiting: waiting)
            case (.running(let reply, let waiting), .runCompleted):
                let result: Result<Output, AgentRuntimeError> =
                    reply.map { .success($0) } ?? .failure(.modelMisbehavior("The turn ended without a reply"))
                turns[update.turn] = .finishing(result, waiting: waiting)
            case (.running(_, let waiting), .runFailed(let error, _)):
                turns[update.turn] = .finishing(.failure(error), waiting: waiting)
            case (.finishing(let result, let waiting), .idle):
                turns[update.turn] = .ended(result)
                return (waiting, result)
            case (.running(_, let waiting), .idle):
                // Idle with no end told: the turn never ran, as one that couldn't open.
                let result = Result<Output, AgentRuntimeError>.failure(.modelMisbehavior("The turn ended without a reply"))
                turns[update.turn] = .ended(result)
                return (waiting, result)
            default:
                break
            }
            return nil
        }
        guard let (waiting, result) = ending else { return }
        for waiter in waiting { waiter.resume(with: result.mapError { $0 }) }
    }

    /// `turn`'s reply, once the agent is idle after it; or what it ended with, thrown.
    func reply(of turn: TurnID) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            let ended = turns.withLock { turns -> Result<Output, AgentRuntimeError>? in
                switch turns[turn] ?? .running(reply: nil, waiting: []) {
                case .ended(let result):
                    return result
                case .running(let reply, let waiting):
                    turns[turn] = .running(reply: reply, waiting: waiting + [continuation])
                    return nil
                case .finishing(let result, let waiting):
                    turns[turn] = .finishing(result, waiting: waiting + [continuation])
                    return nil
                }
            }
            if let ended { continuation.resume(with: ended.mapError { $0 }) }
        }
    }
}

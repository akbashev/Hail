import AnyLanguageModel
import HailCore
import Synchronization

/// What a caller learns of the turns it's in, from the updates on its connection: each turn's reply,
/// once the turn has ended; or what it ended with, if it failed.
final class TurnReplies<Output>: Sendable
where Output: Codable & Sendable & Generable, Output.PartiallyGenerated: Codable & Sendable {
    /// A turn, as its updates have told: running, with its reply if it has one yet, and who waits
    /// for it; or ended.
    private enum Turn {
        case running(reply: Output?, waiting: [CheckedContinuation<Output, any Error>])
        case ended(Result<Output, AgentRuntimeError>)
    }

    private let turns = Mutex<[TurnID: Turn]>([:])

    /// `update`, as it came: a turn's reply is kept, and its end tells whoever waits for it.
    func saw(_ update: AgentRunUpdate<Output>) {
        let ending = turns.withLock { turns -> ([CheckedContinuation<Output, any Error>], Result<Output, AgentRuntimeError>)? in
            guard case .running(let reply, let waiting) = turns[update.turn] ?? .running(reply: nil, waiting: []) else {
                return nil
            }
            let result: Result<Output, AgentRuntimeError>
            switch update.event {
            case .responseRecorded(let content, _):
                turns[update.turn] = .running(reply: content, waiting: waiting)
                return nil
            case .runCompleted:
                result = reply.map { .success($0) } ?? .failure(.modelMisbehavior("The turn ended without a reply"))
            case .runFailed(let error, _):
                result = .failure(error)
            default:
                return nil
            }
            turns[update.turn] = .ended(result)
            return (waiting, result)
        }
        guard let (waiting, result) = ending else { return }
        for waiter in waiting { waiter.resume(with: result.mapError { $0 }) }
    }

    /// `turn`'s reply, once it's ended; or what it ended with, thrown.
    func reply(of turn: TurnID) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            let ended = turns.withLock { turns -> Result<Output, AgentRuntimeError>? in
                switch turns[turn] ?? .running(reply: nil, waiting: []) {
                case .ended(let result):
                    return result
                case .running(let reply, let waiting):
                    turns[turn] = .running(reply: reply, waiting: waiting + [continuation])
                    return nil
                }
            }
            if let ended { continuation.resume(with: ended.mapError { $0 }) }
        }
    }
}

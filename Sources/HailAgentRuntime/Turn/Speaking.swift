import HailCore
import Logging

/// Says an answer aloud while it's written: what's new of the text goes to the agent's model that
/// talks as it comes, and each piece of audio it makes is given on. An answer that can't be said
/// stays as written.
actor Speaking {
    private let writing: AsyncStream<String>.Continuation
    private let work: Task<Void, Never>
    /// The answer, as far as it's been given to the model.
    private var given = ""

    init(
        talking: RunnerTalking, logger: Logger,
        say: @escaping @Sendable (_ piece: Media<AudioFormat>) async throws -> Void
    ) {
        let (text, writing) = AsyncStream.makeStream(of: String.self)
        self.writing = writing
        work = Task {
            do {
                for try await piece in talking.speak(text) { try await say(piece) }
            } catch is CancellationError {
            } catch {
                logger.warning("An answer couldn't be said aloud", metadata: ["error": "\(error)"])
            }
        }
    }

    /// The answer as it's written so far: what's new of it is said next. Written over, it's said
    /// from its start again.
    func wrote(_ text: String) {
        let new = text.hasPrefix(given) ? String(text.dropFirst(given.count)) : " " + text
        given = text
        if !new.isEmpty { writing.yield(new) }
    }

    /// Nothing more is written: it returns once all of it is said.
    func finish() async {
        writing.finish()
        await work.value
    }

    /// The answer isn't to be said any more.
    func stop() {
        writing.finish()
        work.cancel()
    }
}

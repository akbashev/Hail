public import AnyLanguageModel

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// The agent's history: who said what to it, and its work on each.
///
/// Turns come in order, and at most one is open: the last. Compaction moves the work of earlier
/// turns into a summary; what was said to the agent stays, word for word, as far as its budget
/// allows.
public struct AgentHistory: Codable, Sendable, Equatable {
    /// What compacted turns came to.
    public private(set) var earlier: Earlier?
    /// The closed turns since the last compaction, in order.
    public private(set) var closed: [ClosedTurn]
    /// The turn being worked on. One still open after a replay is a turn a crash interrupted.
    public private(set) var open: OpenTurn?

    /// The scopes still open, as the results and notices say, each with the call that opened it,
    /// in the order they were opened: calling them again in that order opens them again, each
    /// child inside the scope it was opened in.
    public var openScopes: [(name: ScopeName, call: ToolCall)] {
        Self.open(carried: earlier?.carried ?? [], in: closed.map(\.steps) + (open.map { [$0.steps] } ?? []))
    }

    /// The scopes open after `turns`, starting from those `carried`: each with the call that
    /// opened it, in order.
    static func open(carried: [Carried], in turns: [[Step]]) -> [(name: ScopeName, call: ToolCall)] {
        var opened = carried.map { (name: $0.name, call: $0.opening) }
        for steps in turns {
            for (index, step) in steps.enumerated() {
                guard let mark = step.scope else { continue }
                opened.removeAll { mark.ended.contains($0.name) }
                guard let name = mark.shown, !opened.contains(where: { $0.name == name }),
                    case .resulted(let result, _) = step,
                    let call = steps[..<index].last(where: {
                        if case .called(let call, _) = $0 { call.id == result.toolCallID } else { false }
                    }),
                    case .called(let opening, _) = call
                else { continue }
                opened.append((name, opening))
            }
        }
        return opened
    }

    public init() {
        self.init(earlier: nil, closed: [], open: nil)
    }

    private init(earlier: Earlier?, closed: [ClosedTurn], open: OpenTurn?) {
        self.earlier = earlier
        self.closed = closed
        self.open = open
    }

    /// The history after `event`. Each step and outcome belongs to the open turn, and a turn
    /// opens only when none is.
    public func applying(_ event: Event) throws(InvalidEvent) -> AgentHistory {
        switch event {
        case .received(let input, let turn):
            if let open { throw .turnStillOpen(open.id) }
            return AgentHistory(earlier: earlier, closed: closed, open: OpenTurn(id: turn, input: input))
        case .called(let call, let at):
            return AgentHistory(earlier: earlier, closed: closed, open: try openTurn().adding(.called(call, at: at)))
        case .resulted(let result, let at):
            return AgentHistory(
                earlier: earlier, closed: closed, open: try openTurn().adding(.resulted(result, at: at)))
        case .noticed(let notice, let at):
            return AgentHistory(earlier: earlier, closed: closed, open: try openTurn().adding(.noticed(notice, at: at)))
        case .replied(let reply):
            return try closing(as: .replied(reply))
        case .failed(let failure):
            return try closing(as: .failed(failure))
        case .cancelled(let at):
            return try closing(as: .cancelled(at: at))
        case .interrupted(let at):
            return try closing(as: .interrupted(at: at))
        case .compacted(let summary, let through, let kept):
            return try folding(through: through, kept: kept).summarized(by: summary)
        }
    }

    /// Everything before `cut` taken out, for a summary to cover: closed turns' inputs join the
    /// earlier ones, of which `kept` stay; the open turn keeps its input, and its work after the
    /// cut.
    public func folding(through cut: Cut, kept: KeptInputs) throws(InvalidEvent) -> Fold {
        let (folded, work): ([ClosedTurn], Int)
        switch cut {
        case .after(let turn) where open?.id == turn:
            (folded, work) = (closed, open?.steps.count ?? 0)
        case .after(let turn):
            guard let last = closed.firstIndex(where: { $0.id == turn }) else { throw .unknownTurn(turn) }
            (folded, work) = (Array(closed[...last]), 0)
        case .within(let turn, let steps):
            // A cut inside the open turn falls after a result, never between a call and its result.
            guard let open, open.id == turn, steps > 0, steps <= open.steps.count,
                case .resulted = open.steps[steps - 1]
            else { throw .invalidCut(cut) }
            (folded, work) = (closed, steps)
        }
        let earlierInputs = earlier?.kept ?? []
        let carrying = carried(
            folding: folded.map(\.steps) + (open.map { [Array($0.steps.prefix(work))] } ?? []),
            staying: closed.dropFirst(folded.count).map(\.steps)
                + (open.map { [Array($0.steps.dropFirst(work))] } ?? []))
        let stays = kept.selecting(earlierInputs + folded.map { Archived(turn: $0.id, input: $0.input) })
        let staying = Set(stays.map(\.turn))
        return Fold(
            kept: stays,
            closed: Array(closed.dropFirst(folded.count)),
            open: open.map { OpenTurn(id: $0.id, input: $0.input, steps: Array($0.steps.dropFirst(work))) },
            folded: folded,
            foldedWork: work > 0
                ? open.map { OpenTurn(id: $0.id, input: $0.input, steps: Array($0.steps.prefix(work))) } : nil,
            dropped: earlierInputs.filter { !staying.contains($0.turn) },
            carried: carrying
        )
    }

    /// What a fold carries: each scope still open after all of it whose opening call is folded,
    /// with its latest page when that's folded too.
    private func carried(folding: [[Step]], staying: [[Step]]) -> [Carried] {
        let before = earlier?.carried ?? []
        let afterFold = Self.open(carried: before, in: folding)
        let stillOpen = Set(Self.open(carried: before, in: folding + staying).map(\.name))
        let shownAfter = Set(staying.flatMap { $0.compactMap { $0.scope?.shown } })
        return afterFold.filter { stillOpen.contains($0.name) }.map { scope in
            let latest =
                shownAfter.contains(scope.name)
                ? nil
                : Self.latest(scope.name, in: folding) ?? before.first { $0.name == scope.name }?.latest
            return Carried(name: scope.name, opening: scope.call, latest: latest)
        }
    }

    /// The call and result that last showed `name`'s page in `turns`.
    private static func latest(_ name: ScopeName, in turns: [[Step]]) -> Shown? {
        for steps in turns.reversed() {
            for (index, step) in steps.enumerated().reversed() {
                guard step.scope?.shown == name, case .resulted(let result, _) = step,
                    let found = steps[..<index].last(where: {
                        if case .called(let call, _) = $0 { call.id == result.toolCallID } else { false }
                    }),
                    case .called(let call, _) = found
                else { continue }
                return Shown(call: call, result: result)
            }
        }
        return nil
    }

    private func openTurn() throws(InvalidEvent) -> OpenTurn {
        guard let open else { throw .noOpenTurn }
        return open
    }

    private func closing(as outcome: Outcome) throws(InvalidEvent) -> AgentHistory {
        let turn = try openTurn()
        return AgentHistory(
            earlier: earlier,
            closed: closed + [ClosedTurn(id: turn.id, input: turn.input, steps: turn.steps, outcome: outcome)],
            open: nil)
    }
}

extension AgentHistory {
    /// The whole history `events` tell, every turn kept: the compactions that fold the agent's
    /// working history are skipped, so each past turn keeps its input, its steps, and how it ended.
    public init(journal events: some Sequence<AgentEvent>) throws(InvalidEvent) {
        var history = AgentHistory()
        for case .history(let event) in events {
            if case .compacted = event { continue }
            history = try history.applying(event)
        }
        self = history
    }
}

extension AgentHistory {
    /// An event the history can't take: replaying one means the journal isn't this agent's.
    public enum InvalidEvent: Error, Sendable, Equatable, Codable {
        /// A turn opened while another still was.
        case turnStillOpen(TurnID)
        /// A step or outcome with no turn open.
        case noOpenTurn
        /// A compaction through a turn the history doesn't have.
        case unknownTurn(TurnID)
        /// A compaction cutting the open turn where it can't: past its work, or between a call and
        /// its result.
        case invalidCut(Cut)
    }

    /// A history with some turns' work taken out, before its summary is written.
    public struct Fold: Sendable, Equatable {
        /// What stays: earlier inputs word for word, the turns after the fold, the open turn.
        public let kept: [Archived]
        public let closed: [ClosedTurn]
        public let open: OpenTurn?
        /// What the summary is to cover: the folded turns, the open turn's work when it's folded,
        /// and earlier inputs no longer kept word for word.
        public let folded: [ClosedTurn]
        public let foldedWork: OpenTurn?
        public let dropped: [Archived]
        /// The scopes still open whose work is folded: kept beside the summary, not in it.
        public let carried: [Carried]

        public func summarized(by summary: Summary) -> AgentHistory {
            AgentHistory(
                earlier: Earlier(summary: summary, kept: kept, carried: carried), closed: closed, open: open)
        }
    }

    /// What was said to the agent: what a turn answers.
    public struct Input: Codable, Sendable, Equatable {
        public let content: GeneratedContent
        public let at: Date

        public init(content: GeneratedContent, at: Date) {
            self.content = content
            self.at = at
        }
    }

    /// The agent's answer, which closes its turn.
    public struct Reply: Codable, Sendable, Equatable {
        public let content: GeneratedContent
        public let at: Date

        public init(content: GeneratedContent, at: Date) {
            self.content = content
            self.at = at
        }
    }

    /// Why a turn ended without an answer.
    public struct Failure: Codable, Sendable, Equatable {
        public let error: AgentRuntimeError
        public let at: Date

        public init(error: AgentRuntimeError, at: Date) {
            self.error = error
            self.at = at
        }
    }

    /// One piece of the agent's work in a turn.
    public enum Step: Codable, Sendable, Equatable {
        /// A tool call the model made.
        case called(ToolCall, at: Date)
        /// A call's result.
        case resulted(ToolResult, at: Date)
        /// What the runtime told the model in the turn, as the model was told it.
        case noticed(Notice, at: Date)

        /// What a result did to a scope, or a scope that ended, as a notice says.
        public var scope: ScopeMark? {
            switch self {
            case .resulted(let result, _): result.scope
            case .noticed(.scopeEnded(let name, _), _): ScopeMark(ended: [name])
            case .called, .noticed: nil
            }
        }
    }

    /// What the runtime tells the model in a turn, of what happened in it: each in the model's
    /// words, as it's told.
    public enum Notice: Codable, Sendable, Equatable {
        /// Its answer ran out while it was thinking, after the tools it called answered.
        case answerRanOut
        /// The turn made all the tool calls a turn may make: no more can be made in it.
        case toolCallsRanOut(limit: Int)
        /// It answered, but not in the form asked for: `written` is what it wrote, which wasn't
        /// taken.
        case answerOutOfShape(written: String)
        /// It asked for the same tool calls as in the round before, which weren't run again.
        /// Nothing records it now, as a repeated round runs like any other; it's kept so that
        /// journals that hold it still read.
        case toolCallsRepeated
        /// A scope that was open didn't open again when the agent started again, and why: it's
        /// ended.
        case scopeEnded(ScopeName, why: String)

        /// The notice as the model reads it.
        public var words: String {
            switch self {
            case .answerRanOut:
                "From the runtime: your answer ran out while you were thinking. The tools you called answered above. Go on from their results to your answer, without going over them again."
            case .toolCallsRepeated:
                "From the runtime: you asked for the same tool calls as in the round before, and they weren't run again. To run them again, call them again; otherwise go on from the results above."
            case .answerOutOfShape(let written):
                "From the runtime: your answer wasn't in the form asked for, so it wasn't taken. You wrote: \"\(written)\". Write it again in that form."
            case .scopeEnded(let name, let why):
                "From the runtime: \(name) ended when you started again: \(why)"
            case .toolCallsRanOut(let limit):
                "From the runtime: this turn has made all \(limit) of its tool calls, so no more can be made in it. Answer now: say what you did and what's left to do, so you can go on when asked."
            }
        }
    }

    /// How a closed turn ended.
    public enum Outcome: Codable, Sendable, Equatable {
        case replied(Reply)
        case failed(Failure)
        /// Abandoned by whoever asked, before it had an answer.
        case cancelled(at: Date)
        /// Cut off by a crash, and closed instead of resumed.
        case interrupted(at: Date)
    }

    /// The turn being worked on: an input, and the work on it so far.
    public struct OpenTurn: Codable, Sendable, Equatable, Identifiable {
        public let id: TurnID
        public let input: Input
        public let steps: [Step]

        init(id: TurnID, input: Input, steps: [Step] = []) {
            self.id = id
            self.input = input
            self.steps = steps
        }

        func adding(_ step: Step) -> OpenTurn {
            OpenTurn(id: id, input: input, steps: steps + [step])
        }
    }

    /// An input, the work on it, and how it ended.
    public struct ClosedTurn: Codable, Sendable, Equatable, Identifiable {
        public let id: TurnID
        public let input: Input
        public let steps: [Step]
        public let outcome: Outcome
    }

    /// What compacted turns came to: their summary, and what was said in them, as far as the
    /// summary doesn't cover it.
    public struct Earlier: Codable, Sendable, Equatable {
        public let summary: Summary
        public let kept: [Archived]
        /// The scopes open when their work was folded: kept, not summarized.
        public let carried: [Carried]
    }

    /// A scope still open whose work was folded into the summary: the call that opened it, to
    /// open it again, and its latest page, when that was folded too, as the model saw it.
    public struct Carried: Codable, Sendable, Equatable {
        public let name: ScopeName
        public let opening: ToolCall
        public let latest: Shown?
    }

    /// A call, and its result, which showed a scope's page.
    public struct Shown: Codable, Sendable, Equatable {
        public let call: ToolCall
        public let result: ToolResult
    }

    /// Where a compaction cuts the history: everything before it goes into the summary.
    public enum Cut: Codable, Sendable, Equatable, Hashable {
        /// After this turn: it, and every turn before it. After the open turn, all of its work.
        case after(TurnID)
        /// Inside the open turn, after its first `steps` steps: every closed turn, and that much
        /// of its work.
        case within(TurnID, steps: Int)
    }

    /// Which earlier inputs stay word for word after a compaction.
    public enum KeptInputs: Codable, Sendable, Equatable {
        case all
        /// From this turn's input on; earlier ones are the summary's.
        case from(TurnID)
        case none

        func selecting(_ inputs: [Archived]) -> [Archived] {
            switch self {
            case .all: inputs
            case .from(let first): Array(inputs.drop { $0.turn != first })
            case .none: []
            }
        }
    }

    /// What was said in a turn whose work is compacted.
    public struct Archived: Codable, Sendable, Equatable {
        public let turn: TurnID
        public let input: Input
    }

    /// What compacted work came to: the summary the model is shown, and the report it was
    /// projected from.
    public struct Summary: Codable, Sendable, Equatable {
        /// What the model is shown in place of the compacted work.
        public let context: GeneratedContent
        /// The compaction report, as generated.
        public let report: GeneratedContent

        public init(context: GeneratedContent, report: GeneratedContent) {
            self.context = context
            self.report = report
        }

        /// The summary before it's written, for measuring what a fold leaves: its framing costs,
        /// its content doesn't.
        public static let unwritten = Summary(context: GeneratedContent(""), report: GeneratedContent(""))
    }

    /// What happened in the agent's history.
    public enum Event: Codable, Sendable, Equatable {
        /// Someone spoke to the agent, opening turn `turn`.
        case received(Input, turn: TurnID)
        case called(ToolCall, at: Date)
        case resulted(ToolResult, at: Date)
        /// The runtime told the model something in the open turn.
        case noticed(Notice, at: Date)
        case replied(Reply)
        case failed(Failure)
        case cancelled(at: Date)
        /// The open turn, cut off by a crash, is closed instead of resumed.
        case interrupted(at: Date)
        /// The work of every turn up to and including `through` is in `summary`. Of the earlier
        /// inputs, those `kept` stay word for word; the rest are the summary's too.
        case compacted(Summary, through: Cut, kept: KeptInputs)
    }
}

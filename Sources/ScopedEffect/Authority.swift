/// The authority layer for scoped effects: who may activate which effect,
/// decided as a value before any capability exists. Built on this module's
/// public scope function —
/// ``withEffect(_:authority:isolation:operation:)`` below is the composition
/// point, the only thing that knows both concepts.
import Synchronization

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

/// Why an effect may not run: in words, and what was refused as the host encodes it, so whoever
/// the call is for can act on it. A refusal written as a string says only why.
public struct EffectRefusal: Codable, Sendable, Equatable, ExpressibleByStringInterpolation, CustomStringConvertible {
    public let reason: String
    /// What was refused, as the host encodes it: empty when it says only why.
    public let refused: Data

    public init(_ reason: String, refused: Data = Data()) {
        self.reason = reason
        self.refused = refused
    }

    public init(stringLiteral reason: String) {
        self.init(reason)
    }

    public init(stringInterpolation: DefaultStringInterpolation) {
        self.init(String(stringInterpolation: stringInterpolation))
    }

    public var description: String { reason }

    /// Refusals as one: each one's reason, and what the first that says what was refused refused.
    public static func joined(_ refusals: [EffectRefusal]) -> EffectRefusal {
        EffectRefusal(
            refusals.map(\.reason).joined(separator: "; "),
            refused: refusals.first { !$0.refused.isEmpty }?.refused ?? Data())
    }
}

/// What whoever decides an effect was asked, when it neither may run nor is refused: in words, for
/// whoever's work it is, and what was asked as the host encodes it, so they can go on once it's
/// answered.
public struct EffectQuestion: Codable, Sendable, Equatable, CustomStringConvertible {
    public let words: String
    /// What was asked, as the host encodes it: empty when it says only the words.
    public let asked: Data

    public init(_ words: String, asked: Data = Data()) {
        self.words = words
        self.asked = asked
    }

    public var description: String { words }
}

/// A tool's command, as its tool declares it: `http.send` is the tool `http`'s command `send`. It's
/// the name an effect is asked for by, when a command made it: written once, where the tool is.
public struct CommandName: Hashable, Codable, Sendable, CustomStringConvertible {
    public let tool: String
    public let command: String

    public init(tool: String, command: String) {
        self.tool = tool
        self.command = command
    }

    public var description: String { "\(tool).\(command)" }
}

/// Where an effect goes, as whoever decides compares it and reads it. Whoever decides knows nothing
/// of what it means: it compares whether one scope is inside another.
public struct EffectPlace: Hashable, Codable, Sendable {
    /// Where this one goes, widest first: a host and then its path, a folder and then what's in
    /// it. Empty for an effect that goes nowhere in particular.
    public let scope: [String]
    /// How much of `scope`, from its start, leave given for good is for: a host with whatever's
    /// under it, not one address. All of it, unless the effect says less.
    public let lasting: Int
    /// This one, as people read it.
    public let words: String

    public init(scope: [String] = [], lasting: Int? = nil, words: String) {
        self.scope = scope
        self.lasting = min(max(lasting ?? scope.count, 0), scope.count)
        self.words = words
    }
}

/// An effect that says where it goes. An authority that asks whoever decides asks for it there, by
/// the command that made it.
public protocol PlacedEffect: ScopedEffect {
    var place: EffectPlace { get }
    /// What it does there, as a command says: what it's asked for by when no tool's command made
    /// it, with its own name for the tool.
    var does: String { get }
}

extension PlacedEffect {
    /// What it's asked for by when no tool's command made it.
    public var command: CommandName { CommandName(tool: name, command: does) }
}

/// What an authority decides of one effect configuration: it may run; it may not; or neither yet,
/// as whoever decides was asked, and the effect doesn't run.
public enum EffectDecision: Sendable, Equatable {
    case granted
    case denied(EffectRefusal)
    case asked(EffectQuestion)

    /// One decision for several effects that run together, each with its name: denied when any is,
    /// saying which and why; else asked when any is, with the first question; else granted.
    public static func all(_ decisions: [(name: String, decision: EffectDecision)]) -> EffectDecision {
        let denials = decisions.compactMap { name, decision -> EffectRefusal? in
            guard case .denied(let refusal) = decision else { return nil }
            return EffectRefusal("\(name): \(refusal.reason)", refused: refusal.refused)
        }
        guard denials.isEmpty else { return .denied(.joined(denials)) }
        for case (_, .asked(let question)) in decisions { return .asked(question) }
        return .granted
    }
}

/// The full authority of one execution lane: which effects it may activate.
///
/// An authority is a value, derived once per activation (or lane, or spawn)
/// by a pure function of the caller's identity and execution context. Every
/// effect activation in that lane is checked against it, so
/// "what may this lane do" is a short, reviewable value rather than a
/// discipline spread across call sites.
///
/// Authority is deny-by-default: the default implementation grants nothing.
public protocol Authority: Sendable {
    /// The decision for one concrete effect activation. It may ask another service, such as a
    /// policy engine or whoever decides for the resource, so it's made as the effect is activated,
    /// against how things are then.
    func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision

    /// One decision for effects that run together, as the parts a composite effect declares do:
    /// they're one group, decided once, and none of them is decided again as it runs. By default
    /// each is decided by itself, and the group is granted when all are. An authority that asks
    /// whoever decides can ask for the whole group at once here.
    func decision(onAll effects: [any ScopedEffect]) async -> EffectDecision

    /// The decision for an effect a tool's command made, `command`: what it's asked for by. By
    /// default it's decided as any effect is.
    func decision<Effect: ScopedEffect>(on effect: Effect, called command: CommandName) async -> EffectDecision
}

extension Authority {
    public func decision<Effect: ScopedEffect>(on effect: Effect, called command: CommandName) async -> EffectDecision {
        await decision(on: effect)
    }

    public func decision(onAll effects: [any ScopedEffect]) async -> EffectDecision {
        var decisions: [(name: String, decision: EffectDecision)] = []
        for effect in effects {
            decisions.append((effect.name, await decision(on: effect)))
        }
        return .all(decisions)
    }

    /// Deny-by-default: an authority that decides nothing decides denial.
    public func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision {
        .denied("the '\(effect.name)' effect is not granted by this authority")
    }
}

/// The wide-open authority: every effect is granted unconditionally. The
/// explicit "no restrictions" value a lane starts from before a narrower
/// authority is derived for it.
public struct FullAuthority: Authority {
    public init() {}

    public func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision {
        .granted
    }
}

/// An authority that requires every member authority to grant an effect.
///
/// This is useful when a broad host/lane policy must be narrowed by a more
/// specific policy, such as a workflow or tool policy. A narrower authority
/// can never widen the permissions of the authorities it is intersected with.
public struct IntersectingAuthority: Authority {
    public let authorities: [any Authority]

    public init(_ authorities: [any Authority]) {
        self.authorities = authorities
    }

    public func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision {
        await every { await $0.decision(on: effect) }
    }

    /// A command's effect is its command's to each of its authorities.
    public func decision<Effect: ScopedEffect>(on effect: Effect, called command: CommandName) async -> EffectDecision {
        await every { await $0.decision(on: effect, called: command) }
    }

    /// A group is one group to each of its authorities.
    public func decision(onAll effects: [any ScopedEffect]) async -> EffectDecision {
        await every { await $0.decision(onAll: effects) }
    }

    private func every(_ decide: (any Authority) async -> EffectDecision) async -> EffectDecision {
        var denials: [EffectRefusal] = []
        var asked: EffectQuestion?
        for authority in authorities {
            switch await decide(authority) {
            case .granted: continue
            case .denied(let refusal): denials.append(refusal)
            case .asked(let question): asked = asked ?? question
            }
        }
        guard denials.isEmpty else { return .denied(.joined(denials)) }
        return asked.map(EffectDecision.asked) ?? .granted
    }
}

/// An authority assembled from per-domain decision closures, as a value.
///
/// ```swift
/// let authority = CompositeAuthority()
///     .granting(for: FileEffect.self, decide: FileEffect.pathPolicy(scopedTo: workspace))
///     .grantingAll(for: NetworkEffect.self)
/// // TerminalEffect is not mentioned: closed (deny-by-default).
/// ```
public struct CompositeAuthority: Authority {
    /// Decision closures keyed by domain. Type-erased at rest, re-typed on
    /// lookup by the generic cast.
    private var decisions: [ObjectIdentifier: @Sendable (any ScopedEffect) -> EffectDecision]

    public init() {
        decisions = [:]
    }

    /// Returns a copy with `decide` installed for `domain`.
    public func granting<Effect: ScopedEffect>(
        for domain: Effect.Type,
        decide: @escaping @Sendable (Effect) -> EffectDecision
    ) -> CompositeAuthority {
        var copy = self
        copy.decisions[ObjectIdentifier(domain)] = { effect in
            guard let typed = effect as? Effect else {
                return .denied("the '\(effect.name)' effect is not granted by this authority")
            }
            return decide(typed)
        }
        return copy
    }

    /// Returns a copy with `domain` unconditionally granted.
    public func grantingAll<Effect: ScopedEffect>(for domain: Effect.Type) -> CompositeAuthority {
        granting(for: domain) { _ in .granted }
    }

    public func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision {
        if let composite = effect as? any CompositeScopedEffect {
            return await composite.decision(using: self)
        }

        guard let decide = decisions[ObjectIdentifier(Effect.self)] else {
            return .denied("the '\(effect.name)' effect is not granted by this authority")
        }
        return decide(effect)
    }
}

/// Thrown when an ``Authority`` refuses to open a scope.
public struct EffectDenied: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    /// The denied effect's ``ScopedEffect/name``.
    public let effect: String
    /// Why the authority refused, and what it refused.
    public let refusal: EffectRefusal

    public init(effect: String, refusal: EffectRefusal) {
        self.effect = effect
        self.refusal = refusal
    }

    public var description: String { "effect '\(effect)' denied: \(refusal)" }
}

/// Thrown when an ``Authority`` neither grants nor refuses an effect: whoever decides was asked,
/// and the effect didn't run. Nothing failed: whoever's work it is goes on once it's answered.
public struct EffectAsked: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    /// The effect's ``ScopedEffect/name``.
    public let effect: String
    /// What was asked.
    public let question: EffectQuestion

    public init(effect: String, question: EffectQuestion) {
        self.effect = effect
        self.question = question
    }

    public var description: String { "\(question)" }
}

/// Reports every effect decision at the scope gate — the audit hook the
/// "watch the denial log, widen lanes by evidence" discipline needs. Silent
/// by default; the application installs its observer once at bootstrap.
/// Grants and denials both flow through, so the log measures how lanes are
/// actually used, not just how they fail.
public enum EffectAudit {
    // The closure rides in a box on purpose. A *bare* function value stored
    // in `Mutex`'s generic storage is re-wrapped in a re-abstraction thunk on
    // every round-trip through `withLock`'s `inout` boundary, and each wrap
    // *nests* instead of replacing (swiftlang/swift#54724, #49727). `record`
    // is called from many generic specializations at once (`withEffect`,
    // many generic effect operations) whose representations alternate, so
    // the stored closure never converges and gains one thunk layer per call —
    // calling it walks the whole nest, and the process dies of stack overflow
    // after hours of healthy uptime (crash point scales linearly with stack
    // size). Boxing the closure in a struct avoids the conversion entirely:
    // the struct's type matches exactly on both sides of the boundary, so
    // nothing is re-abstracted and nothing accumulates.
    private struct ObserverBox: Sendable {
        var observe: @Sendable (any ScopedEffect, EffectDecision) -> Void
    }

    // `nil` means "no observer": `record` is then a load, a nil check, and a
    // return.
    private static let observer = Mutex<ObserverBox?>(nil)

    /// Installs the process-wide observer (once, at bootstrap). `nil`
    /// restores silence.
    public static func install(_ observer: (@Sendable (any ScopedEffect, EffectDecision) -> Void)?) {
        self.observer.withLock { $0 = observer.map { ObserverBox(observe: $0) } }
    }

    static func record(_ effect: any ScopedEffect, _ decision: EffectDecision) {
        // Snapshot, then call outside the lock: the observer runs arbitrary
        // code (logging, IO) and no lock should be held across it.
        guard let box = observer.withLock({ $0 }) else { return }
        box.observe(effect, decision)
    }
}

/// Opens an effect scope only if `authority` grants the activation, throwing
/// ``EffectDenied`` otherwise.
///
/// This is the runtime choke point: the effect configuration and the
/// authority are both values, so the decision is pure and evaluated once per
/// activation, *before* any token exists. A composite effect is decided with
/// the parts it declares, as one group: those aren't decided again as they run. On `.granted` the module's internal
/// token-minting scope opens and vends its token.
public func withEffect<Effect: ScopedEffect, Result>(
    _ effect: Effect,
    authority: any Authority,
    called command: CommandName? = nil,
    isolation: isolated (any Actor)? = #isolation,
    operation: (borrowing EffectToken<Effect>) async throws -> Result
) async throws -> Result {
    // Made by a tool's command, it's decided as that command's.
    let decision =
        if let command { await authority.decision(on: effect, called: command) } else { await authority.decision(on: effect) }
    EffectAudit.record(effect, decision)
    switch decision {
    case .granted:
        return try await _withEffectUnchecked(
            effect,
            authority: authority,
            decided: declaredParts(of: effect),
            operation: operation
        )
    case .denied(let refusal):
        throw EffectDenied(effect: effect.name, refusal: refusal)
    case .asked(let question):
        throw EffectAsked(effect: effect.name, question: question)
    }
}

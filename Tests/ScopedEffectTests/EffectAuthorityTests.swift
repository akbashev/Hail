// A test may use all of Foundation, on Linux too.
import Foundation
import ScopedEffect
import Synchronization
import Testing

/// A demo effect for the decision layer: configuration on the outside,
/// operations gated on the token.
private struct DecisionGreeterEffect: ScopedEffect {
    let name = "greeter"
    let greeting: String

    static func run(
        in token: borrowing EffectToken<DecisionGreeterEffect>
    ) async throws {
        _ = token.withConfiguration { $0.greeting }
    }
}

/// A second domain, to prove per-domain decisions stay separate.
private struct FarewellEffect: ScopedEffect {
    let name = "farewell"

    static func run(
        in token: borrowing EffectToken<FarewellEffect>
    ) async throws {
        _ = token.withConfiguration { $0.name }
    }
}

private struct SchedulingEffect: ScopedEffect {
    let name = "scheduler"

    static func run(
        in token: borrowing EffectToken<SchedulingEffect>
    ) async throws {
        _ = token.withConfiguration { $0.name }
    }
}

private struct ChildRunnableEffect: ScopedEffect, Hashable {
    typealias Output = String

    let name = "child-runnable"
    let value: String

    static func run(
        in token: borrowing EffectToken<ChildRunnableEffect>
    ) async throws -> String {
        token.withConfiguration { $0.value }
    }
}

private struct ParentEffect: ScopedEffect {
    let name = "parent"
    let child: ChildRunnableEffect

    static func run(
        in token: borrowing EffectToken<ParentEffect>
    ) async throws {
        _ = token.withConfiguration { $0.child }
    }
}

/// An effect built from a child, which it runs.
private struct ComposedEffect: CompositeScopedEffect {
    typealias Output = String

    let name = "composed"
    let child: ChildRunnableEffect

    var childEffects: [any ScopedEffect] { [child] }

    static func run(in token: borrowing EffectToken<ComposedEffect>) async throws -> String {
        try await token.run(token.withConfiguration { $0.child })
    }
}

/// An effect built from two children: it runs both, then one it didn't declare.
private struct PairedEffect: CompositeScopedEffect {
    typealias Output = [String]

    let name = "paired"
    let first: ChildRunnableEffect
    let second: ChildRunnableEffect
    /// Run as well, and not declared.
    let undeclared: ChildRunnableEffect?

    var childEffects: [any ScopedEffect] { [first, second] }

    static func run(in token: borrowing EffectToken<PairedEffect>) async throws -> [String] {
        let effect = token.withConfiguration { $0 }
        var ran = [try await token.run(effect.first), try await token.run(effect.second)]
        if let undeclared = effect.undeclared { ran.append(try await token.run(undeclared)) }
        return ran
    }
}

/// An effect built from a child that can't be told from another, as it isn't `Hashable`.
private struct OpaquePartEffect: CompositeScopedEffect {
    let name = "opaque-part"
    let child = SchedulingEffect()

    var childEffects: [any ScopedEffect] { [child] }

    static func run(in token: borrowing EffectToken<OpaquePartEffect>) async throws {
        try await token.run(token.withConfiguration { $0.child })
    }
}

/// Grants everything, and keeps what it was asked: each effect by itself, and each group.
private final class RecordingAuthority: Authority {
    let single = Mutex<[String]>([])
    let groups = Mutex<[[String]]>([])
    /// Whether it decides a group as one, or leaves each of its effects to be decided by itself.
    let decidesGroups: Bool

    init(decidesGroups: Bool) { self.decidesGroups = decidesGroups }

    func decision<Effect: ScopedEffect>(on effect: Effect) async -> EffectDecision {
        if let composite = effect as? any CompositeScopedEffect { return await composite.decision(using: self) }
        single.withLock { $0.append((effect as? ChildRunnableEffect)?.value ?? effect.name) }
        return .granted
    }

    func decision(onAll effects: [any ScopedEffect]) async -> EffectDecision {
        guard decidesGroups else {
            var decisions: [(name: String, decision: EffectDecision)] = []
            for effect in effects { decisions.append((effect.name, await decision(on: effect))) }
            return .all(decisions)
        }
        groups.withLock { $0.append(effects.map { ($0 as? ChildRunnableEffect)?.value ?? $0.name }) }
        return .granted
    }
}

extension EffectToken where Effect == DecisionGreeterEffect {
    func greet(_ who: String) -> String {
        withConfiguration { "\($0.greeting), \(who)!" }
    }
}

@Suite("Effect authority decisions")
struct EffectAuthorityTests {

    @Test("An empty authority denies by default")
    func denyByDefault() async {
        let authority = CompositeAuthority()
        #expect(
            await authority.decision(on: DecisionGreeterEffect(greeting: "Hi"))
                != .granted
        )
    }

    @Test("granting(for:decide:) applies the closure to its domain only")
    func compositeLookup() async {
        let authority = CompositeAuthority()
            .granting(for: DecisionGreeterEffect.self) { effect in
                effect.greeting.isEmpty ? .denied("empty greeting") : .granted
            }

        #expect(await authority.decision(on: DecisionGreeterEffect(greeting: "Hello")) == .granted)
        #expect(
            await authority.decision(on: DecisionGreeterEffect(greeting: "")) == .denied("empty greeting")
        )
        // A domain with no closure stays closed.
        #expect(await authority.decision(on: FarewellEffect()) != .granted)
    }

    @Test("grantingAll(for:) grants its domain unconditionally")
    func grantingAll() async {
        let authority = CompositeAuthority()
            .grantingAll(for: DecisionGreeterEffect.self)
        #expect(await authority.decision(on: DecisionGreeterEffect(greeting: "")) == .granted)
        #expect(await authority.decision(on: FarewellEffect()) != .granted)
    }

    @Test("Builders return copies and do not mutate the receiver")
    func valueSemantics() async {
        let base = CompositeAuthority()
        let extended = base.grantingAll(for: DecisionGreeterEffect.self)
        #expect(await base.decision(on: DecisionGreeterEffect(greeting: "Hi")) != .granted)
        #expect(await extended.decision(on: DecisionGreeterEffect(greeting: "Hi")) == .granted)
    }

    @Test("Combined effects delegate authority to every component")
    func combinedEffects() async {
        let authority = CompositeAuthority()
            .grantingAll(for: DecisionGreeterEffect.self)
            .grantingAll(for: SchedulingEffect.self)

        let requirements = DecisionGreeterEffect(greeting: "Hello")
            .combined(with: SchedulingEffect())

        #expect(await authority.decision(on: requirements) == .granted)

        let denied = CompositeAuthority()
            .grantingAll(for: DecisionGreeterEffect.self)
            .granting(for: SchedulingEffect.self) { _ in .denied("scheduler is disabled") }

        #expect(
            await denied.decision(on: requirements)
                == .denied("scheduler: scheduler is disabled")
        )
    }

    @Test("Combined effects compose recursively")
    func nestedCombinedEffects() async {
        let requirements = DecisionGreeterEffect(greeting: "Hello")
            .combined(with: SchedulingEffect())
            .combined(with: FarewellEffect())

        let authority = CompositeAuthority()
            .grantingAll(for: DecisionGreeterEffect.self)
            .grantingAll(for: SchedulingEffect.self)
            .granting(for: FarewellEffect.self) { _ in .denied("farewell is disabled") }

        #expect(
            await authority.decision(on: requirements)
                == .denied("farewell: farewell is disabled")
        )
    }

    @Test("A combined token can re-enter either component capability")
    func combinedTokenComponents() async throws {
        let requirements = DecisionGreeterEffect(greeting: "Hello")
            .combined(with: SchedulingEffect())
        let authority = CompositeAuthority()
            .grantingAll(for: DecisionGreeterEffect.self)
            .grantingAll(for: SchedulingEffect.self)

        let names = try await withEffect(requirements, authority: authority) { token in
            try await token.withLeft { leftToken in
                let leftName = leftToken.withConfiguration { $0.name }
                return try await token.withRight { rightToken in
                    let rightName = rightToken.withConfiguration { $0.name }
                    return "\(leftName),\(rightName)"
                }
            }
        }

        #expect(names == "greeter,scheduler")
    }

    @Test("FullAuthority grants any domain")
    func fullAuthority() async {
        let authority = FullAuthority()
        #expect(await authority.decision(on: DecisionGreeterEffect(greeting: "")) == .granted)
        #expect(await authority.decision(on: FarewellEffect()) == .granted)
    }

    @Test("The gated scope runs on grant and vends a working token")
    func gatedScopeRunsOnGrant() async throws {
        let authority = CompositeAuthority().grantingAll(for: DecisionGreeterEffect.self)
        let greeting = try await withEffect(DecisionGreeterEffect(greeting: "Hello"), authority: authority) { token in
            token.greet("authority")
        }
        #expect(greeting == "Hello, authority!")
    }

    @Test("The gated scope throws EffectDenied before any token exists")
    func gatedScopeThrowsOnDeny() async {
        let authority = CompositeAuthority()
            .granting(for: DecisionGreeterEffect.self) { _ in .denied("test refusal") }
        var activated = false
        do {
            _ = try await withEffect(DecisionGreeterEffect(greeting: "Hello"), authority: authority) { token in
                activated = true
                return token.greet("x")
            }
            Issue.record("expected EffectDenied")
        } catch let denial as EffectDenied {
            #expect(denial.effect == "greeter")
            #expect(denial.refusal.reason == "test refusal")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(!activated)
    }

    @Test("Asked of whoever decides, the gated scope throws EffectAsked, and nothing runs")
    func gatedScopeThrowsOnAsked() async {
        let question = EffectQuestion("May it greet?", asked: Data("greeting".utf8))
        let authority = CompositeAuthority()
            .granting(for: DecisionGreeterEffect.self) { _ in .asked(question) }
        var activated = false
        do {
            _ = try await withEffect(DecisionGreeterEffect(greeting: "Hello"), authority: authority) { token in
                activated = true
                return token.greet("x")
            }
            Issue.record("expected EffectAsked")
        } catch let asked as EffectAsked {
            #expect(asked.effect == "greeter")
            #expect(asked.question == question)
            #expect("\(asked)" == "May it greet?")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(!activated)
    }

    @Test("Several decisions are one: denied before asked, asked before granted")
    func severalDecisionsAreOne() async {
        let question = EffectQuestion("May it?")
        #expect(EffectDecision.all([("a", .granted), ("b", .granted)]) == .granted)
        #expect(EffectDecision.all([("a", .granted), ("b", .asked(question))]) == .asked(question))
        #expect(
            EffectDecision.all([("a", .asked(question)), ("b", .denied("no"))]) == .denied(EffectRefusal("b: no")))

        let asks = CompositeAuthority().granting(for: DecisionGreeterEffect.self) { _ in .asked(question) }
        let grants = CompositeAuthority().grantingAll(for: DecisionGreeterEffect.self)
        let refuses = CompositeAuthority().granting(for: DecisionGreeterEffect.self) { _ in .denied("no") }
        let effect = DecisionGreeterEffect(greeting: "Hello")
        #expect(await IntersectingAuthority([grants, asks]).decision(on: effect) == .asked(question))
        #expect(await IntersectingAuthority([asks, refuses]).decision(on: effect) == .denied("no"))
    }

    @Test("Deny-by-default also closes the gated scope")
    func gatedScopeDenyByDefault() async {
        await #expect(throws: EffectDenied.self) {
            try await withEffect(DecisionGreeterEffect(greeting: "Hi"), authority: CompositeAuthority()) { token in
                token.greet("x")
            }
        }
    }

    @Test("A parent token cannot bypass a denied child effect")
    func childAuthorityIsChecked() async {
        let child = ChildRunnableEffect(value: "secret")
        let parent = ParentEffect(child: child)
        let authority = CompositeAuthority()
            .grantingAll(for: ParentEffect.self)
            .granting(for: ChildRunnableEffect.self) { _ in
                .denied("child is disabled")
            }

        await #expect(throws: EffectDenied.self) {
            try await withEffect(parent, authority: authority) { token in
                try await token.run(child)
            }
        }
    }

    @Test("An executable effect runs from its exact authorized token")
    func executableEffectRuns() async throws {
        let effect = ChildRunnableEffect(value: "ok")
        let authority = CompositeAuthority()
            .grantingAll(for: ChildRunnableEffect.self)

        let value = try await withEffect(effect, authority: authority) { token in
            try await ChildRunnableEffect.run(in: token)
        }

        #expect(value == "ok")
    }

    @Test("A refusal keeps what was refused, as its host encoded it, through a composite's child")
    func refusalKeepsWhatWasRefused() async {
        let refused = Data("exactly this".utf8)
        let authority = CompositeAuthority()
            .granting(for: ChildRunnableEffect.self) { _ in .denied(EffectRefusal("not here", refused: refused)) }
        let composed = ComposedEffect(child: ChildRunnableEffect(value: "ok"))
        // Refused up front, as the composite: it says which child refused, and keeps what it refused.
        let refusal = EffectRefusal("child-runnable: not here", refused: refused)
        await #expect(throws: EffectDenied(effect: "composed", refusal: refusal)) {
            try await withEffect(composed, authority: authority) { token in try await ComposedEffect.run(in: token) }
        }
    }

    @Test("A composite's declared parts are decided once, with it, and not again as they run")
    func declaredPartsAreDecidedOnce() async throws {
        let authority = RecordingAuthority(decidesGroups: false)
        let paired = PairedEffect(
            first: ChildRunnableEffect(value: "a"), second: ChildRunnableEffect(value: "b"), undeclared: nil)
        let ran = try await withEffect(paired, authority: authority) { token in try await PairedEffect.run(in: token) }
        #expect(ran == ["a", "b"])
        #expect(authority.single.withLock { $0 } == ["a", "b"])
    }

    @Test("A part a composite runs without declaring it is decided as it runs")
    func undeclaredPartsAreDecidedAsTheyRun() async throws {
        let authority = RecordingAuthority(decidesGroups: false)
        let paired = PairedEffect(
            first: ChildRunnableEffect(value: "a"), second: ChildRunnableEffect(value: "b"),
            undeclared: ChildRunnableEffect(value: "c"))
        _ = try await withEffect(paired, authority: authority) { token in try await PairedEffect.run(in: token) }
        #expect(authority.single.withLock { $0 } == ["a", "b", "c"])

        // Refused as it runs, with the declared ones granted up front.
        let refusing = CompositeAuthority().granting(for: ChildRunnableEffect.self) {
            $0.value == "c" ? .denied("not c") : .granted
        }
        await #expect(throws: EffectDenied(effect: "child-runnable", refusal: "not c")) {
            try await withEffect(paired, authority: refusing) { token in try await PairedEffect.run(in: token) }
        }
    }

    @Test("A declared part that can't be told from another is decided again as it runs")
    func opaquePartsAreDecidedAsTheyRun() async throws {
        let authority = RecordingAuthority(decidesGroups: false)
        try await withEffect(OpaquePartEffect(), authority: authority) { token in
            try await OpaquePartEffect.run(in: token)
        }
        #expect(authority.single.withLock { $0 } == ["scheduler", "scheduler"])
    }

    @Test("An authority is given a composite's declared parts together, as one group")
    func anAuthorityDecidesAGroupAsOne() async throws {
        let authority = RecordingAuthority(decidesGroups: true)
        let paired = PairedEffect(
            first: ChildRunnableEffect(value: "a"), second: ChildRunnableEffect(value: "b"), undeclared: nil)
        _ = try await withEffect(paired, authority: authority) { token in try await PairedEffect.run(in: token) }
        #expect(authority.groups.withLock { $0 } == [["a", "b"]])
        #expect(authority.single.withLock { $0 }.isEmpty)

        // Each authority of several is given the group as one.
        let other = RecordingAuthority(decidesGroups: true)
        _ = try await withEffect(paired, authority: IntersectingAuthority([authority, other])) { token in
            try await PairedEffect.run(in: token)
        }
        #expect(other.groups.withLock { $0 } == [["a", "b"]])
    }

    @Test("Every gated decision is reported to the audit observer")
    func auditReportsDecisions() async throws {
        await EffectAuditTurnstile.shared.enter()
        defer { Task { await EffectAuditTurnstile.shared.leave() } }
        let entries = Mutex<[(String, EffectDecision)]>([])
        EffectAudit.install { effect, decision in
            entries.withLock { $0.append((effect.name, decision)) }
        }
        // Restore silence however the test ends, so a failure below can't
        // leave the process-global observer installed for other suites.
        defer { EffectAudit.install(nil) }

        let effect = AuditProbeEffect()
        let granting = CompositeAuthority().grantingAll(for: AuditProbeEffect.self)
        _ = try await withEffect(effect, authority: granting) { token in
            token.probe()
        }
        await #expect(throws: EffectDenied.self) {
            try await withEffect(effect, authority: CompositeAuthority()) { token in
                token.probe()
            }
        }

        // Suites run in parallel, so other tests' decisions land here too —
        // filter to this probe's effect.
        let recorded = entries.withLock { $0 }.filter { $0.0 == "audit-probe" }
        // #require, not #expect: a failed #expect would continue into the
        // indexing below and trap, crashing the whole test process.
        try #require(recorded.count == 2)
        #expect(recorded[0].1 == .granted)
        #expect(recorded[1].1 != .granted)
    }
}

/// The audit test's own effect, so parallel suites don't pollute its entries.
private struct AuditProbeEffect: ScopedEffect {
    let name = "audit-probe"

    static func run(
        in token: borrowing EffectToken<AuditProbeEffect>
    ) async throws {
        _ = token.withConfiguration { $0.name }
    }
}

extension EffectToken where Effect == AuditProbeEffect {
    func probe() -> String { "probed" }
}

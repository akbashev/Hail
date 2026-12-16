import DistributedCluster
import Foundation
import Testing

/// An actor that holds a call open until it has something to give, as an agent's activity
/// sequence's pull does.
distributed actor ParkedWaits {
    typealias ActorSystem = ClusterSystem
    private var waiter: CheckedContinuation<Int, Never>?

    distributed func next() async -> Int {
        await withCheckedContinuation { waiter = $0 }
    }

    distributed func publish(_ value: Int) {
        waiter?.resume(returning: value)
        waiter = nil
    }
}

/// A call to another node that waits for what's next: given within the cluster's call timeout, it
/// answers; given after, the caller has been cut off already. What reads another node's actor as
/// a sequence has to hold up past that.
@Suite(.serialized) struct ParkedCallTests {
    @Test func aCallThatWaitsAcrossNodes() async throws {
        let a = await ClusterSystem("parked-a") {
            $0.bindPort = Int.random(in: 30_000...34_999)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
        }
        let b = await ClusterSystem("parked-b") {
            $0.bindPort = Int.random(in: 35_000...39_999)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
        }
        defer {
            a.shutDownOffTasks()
            b.shutDownOffTasks()
        }
        a.cluster.join(endpoint: a.cluster.endpoint)
        b.cluster.join(endpoint: a.cluster.endpoint)
        try await a.cluster.waitFor(b.cluster.node, .up, within: .seconds(10))
        let waits = ParkedWaits(actorSystem: a)
        let remote = try ParkedWaits.resolve(id: waits.id, using: b)

        // Within the timeout: answered.
        let quick = Task { try await remote.next() }
        try await Task.sleep(for: .seconds(2))
        try await waits.publish(2)
        #expect(try await quick.value == 2)

        // Past it: the caller is cut off before what it waited for is given.
        let slow = Task { try await remote.next() }
        try await Task.sleep(for: .seconds(8))
        try await waits.publish(8)
        await #expect(throws: RemoteCallError.self) { try await slow.value }
        _ = waits
    }
}

import AnyLanguageModel
import AnySpeechModel
import DistributedCluster
import EventSourcing
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import HailModelRuntime
import ScopedEffect
import Testing
import VirtualActors

@testable import HailAgentRuntime

/// An agent's model that talks is asked on the agent's runner: the text goes over as it's written,
/// and each piece of audio comes back as it's made.
@Suite("Talking through a runner", .serialized)
struct TalkingThroughRunnerTests {
    @Test("text given as it's written is said sentence by sentence, its audio coming back in order")
    func textIsSaidAsItArrives() async throws {
        let rate = try AnySpeechModel.SampleRate(hertz: 24_000)
        let talks = Talks(chunk: AudioChunk(samples: [0, 1], sampleRate: rate))
        let store = MemoryEventStore()
        let workspace = FileManager.default.temporaryDirectory.appending(path: "talking-\(UUID().uuidString)")
        let runtime = try AgentRuntimePlugin(
            maxToolRounds: 5,
            routerConfiguration: try ModelRouterConfiguration(temperature: 0.7),
            speechModelProvider: { _, _, _ in talks },
            authority: { _ in FullAuthority() },
            workspaceProvider: { spawn in AgentWorkspace(rootPath: workspace.appending(path: spawn.workspaceID.rawValue).path) },
            modelSelectionProvider: { _, _ in NonEmpty<[Model]>(Model(id: try AgentModel("test/talks"), abilities: [.talk])) })
        let system = await ClusterSystem("talking") {
            $0.bindPort = Int.random(in: 30_000...40_000)
            $0.autoLeaderElection = .lowestReachable(minNumberOfMembers: 1)
            $0.plugins.install(plugin: ClusterSingletonPlugin())
            $0.plugins.install(plugin: ClusterJournalPlugin(factory: { _ in store }))
            $0.plugins.install(plugin: ClusterVirtualActorsPlugin.configuring(&$0))
            $0.plugins.install(plugin: runtime)
        }
        defer { system.shutDownOffTasks() }
        let node = await VirtualNode(actorSystem: system)
        system.cluster.join(endpoint: system.cluster.endpoint)
        try await system.cluster.joined(within: .seconds(30))
        let agentID = AgentID(role: Role("planner"), contextID: AgentContextID("talking-\(UUID().uuidString)"))

        let talking = try await system.agentRuntime.talking(for: "test/talks", agentID: agentID)
        let (text, writing) = AsyncStream.makeStream(of: String.self)
        writing.yield("It's sunny. The high")
        writing.yield(" is four degrees.")
        writing.finish()
        var sound: [Frame] = []
        for try await frame in talking.speak(text) { sound.append(frame) }

        // Its sound starts once, saying what it is; a chunk for each sentence; and it ends.
        let chunk = Frame.chunk(Data([0, 0, 0xFF, 0x7F]))
        #expect(sound == [.start(Header(MediaType(rawValue: "audio/pcm;rate=24000"))), chunk, chunk, .end])
        #expect(talks.said == ["It's sunny.", "The high is four degrees."])
        _ = node
    }
}

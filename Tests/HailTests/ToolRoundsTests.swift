import AnyLanguageModel
import DistributedCluster
// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import Synchronization
import Testing

@testable import HailAgentRuntime
@testable import HailModelRuntime

/// A round of tool calls a model made in a turn, as far as its history doesn't keep it, is given back
/// to it with its calls when the turn asks it again: what it reasoned to make them, and its
/// provider's state for the round and for each call. Never once the turn is over, and never kept.
@Suite("A turn's tool rounds")
struct ToolRoundsTests {
    let agentID = AgentID(role: Role("tester"), contextID: AgentContextID("tool-rounds"))
    static let reasoning = ModelReasoning.sealed(ProviderState(signature: Data("seal".utf8)))
    static let roundState = ProviderState(values: ["text": "I'll check the weather."])
    static let callState = ProviderState(values: ["thought": "signature-1"])
    static let call = ToolCall(id: "call-1", name: "weather", arguments: GeneratedContent(properties: [:]))
    static let round = ToolRound(
        firstCallID: "call-1", reasoning: [reasoning], state: roundState, callStates: ["call-1": callState])

    /// A request's tool rounds are read from its session after the prompt: the reasoning before each,
    /// and its provider's state for it and each call. Reasoning before the answer isn't a round's.
    @Test
    func anEndpointSaysWhatRoundsItsModelMade() {
        let transcript = Transcript(entries: [
            .prompt(Transcript.Prompt(segments: [.text(.init(content: "weather?"))])),
            .reasoning(Transcript.Reasoning(segments: [], signature: Data("seal".utf8))),
            .toolCalls(
                Transcript.ToolCalls(
                    [
                        Transcript.ToolCall(
                            id: "call-1", toolName: "weather", arguments: GeneratedContent(properties: [:]),
                            providerMetadata: ["thought": "signature-1"])
                    ], providerMetadata: ["text": "I'll check the weather."])),
            .toolOutput(Transcript.ToolOutput(id: "call-1", toolName: "weather", segments: [.text(.init(content: "7"))])),
            .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "It's 7."))])),
            .response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It's 7 degrees."))])),
        ])
        #expect(AnyLanguageModelEndpoint.toolRounds(in: transcript) == [Self.round])
    }

    /// Given back to the provider, a round's state is where it came from.
    @Test
    func theProvidersStateGoesBackWhereItCameFrom() throws {
        let entries = try TranscriptMapping.transcript(from: [
            .reasoning(Self.reasoning),
            .toolCalls(ToolCallsEntry(NonEmpty(Self.call), state: Self.roundState, callStates: ["call-1": Self.callState])),
        ])
        guard case .reasoning(let reasoning) = entries.first, case .toolCalls(let calls) = entries.last else {
            Issue.record("Expected reasoning, then the calls")
            return
        }
        #expect(reasoning.signature == Data("seal".utf8))
        #expect(calls.providerMetadata == ["text": "I'll check the weather."])
        #expect(calls.first?.providerMetadata == ["thought": "signature-1"])
    }

    /// The open turn's round goes with its call; a closed turn's doesn't.
    @Test
    func theOpenTurnGetsItsRoundsBack() throws {
        var history = AgentHistory()
        for event: AgentHistory.Event in [
            .received(.init(content: try Content("weather?"), at: Date()), turn: TurnID()),
            .called(Self.call, at: Date()),
            .resulted(ToolResult(toolCallID: "call-1", name: "weather", output: .text("7")), at: Date()),
        ] {
            history = try history.applying(event)
        }
        let context = PromptContext(
            agentID: agentID, definition: AgentDefinition(role: agentID.role, behavior: .init(systemPrompt: "sys")),
            models: NonEmpty<[Model]>(Model(id: try AgentModel("test/fake"), abilities: [.text])), history: history,
            contextManifest: ContextManifest(items: []))

        let open = assembleStandardPrompt(context.with(toolRounds: ToolRounds().keeping(Self.round)))
        #expect(open.openTurn.count == 4)
        #expect(open.openTurn[1] == .reasoning(Self.reasoning))
        #expect(
            open.openTurn[2]
                == .toolCalls(ToolCallsEntry(NonEmpty(Self.call), state: Self.roundState, callStates: ["call-1": Self.callState])))

        let closed = try history.applying(.replied(.init(content: try Content("7 degrees"), at: Date())))
        let after = assembleStandardPrompt(context.with(history: closed).with(toolRounds: ToolRounds().keeping(Self.round)))
        #expect(!after.entries.contains(.reasoning(Self.reasoning)))
        #expect(
            !after.entries.contains {
                if case .toolCalls(let entry) = $0 { entry.state != nil || !entry.callStates.isEmpty } else { false }
            })
    }

    /// Asked again in the same turn, here for an answer out of shape, the model gets its round back
    /// with its call.
    @Test
    func askedAgainTheModelGetsItsRoundBack() async throws {
        let journal = Journal()
        let model = MakesARound()
        let definition = AgentDefinition(role: agentID.role, behavior: .init(systemPrompt: "sys"))
        let context: @Sendable () async throws -> TurnContext = { [agentID] in
            let promptContext = PromptContext(
                agentID: agentID, definition: definition,
                models: NonEmpty<[Model]>(Model(id: try AgentModel("test/fake"), abilities: [.text])),
                history: await journal.history, contextManifest: ContextManifest(items: []))
            return TurnContext(preparedRequest: assembleStandardPrompt(promptContext), promptContext: promptContext)
        }
        let loop = ReasoningLoop(
            agentID: agentID, authority: FullAuthority(),
            context: { () async throws(AgentRuntimeError) in try await Self.made(context) },
            rebuildContext: { _ async throws(AgentRuntimeError) in try await Self.made(context) },
            endpoint: { _ in model }, session: { _ in AgentSession() },
            emit: { event in await journal.record(event) }, recordActivity: { _ in },
            clock: ContinuousClock(), maxToolRounds: 4)

        let system = await ClusterSystem("tool-rounds") { $0.bindPort = Int.random(in: 30_000...40_000) }
        defer { system.shutDownOffTasks() }
        let connection = AgentConnection<String>(actorSystem: system) { _ in }
        try await loop.run(
            try Content("weather?"),
            opening: .received(.init(content: try Content("weather?"), at: Date())),
            through: connection)

        let requests = model.requests.withLock { $0 }
        #expect(requests.count == 2)
        let again = try #require(requests.last)
        let call = try #require(again.firstIndex { if case .toolCalls = $0 { true } else { false } })
        #expect(again[again.index(before: call)] == .reasoning(Self.reasoning))
        #expect(
            again[call]
                == .toolCalls(ToolCallsEntry(NonEmpty(Self.call), state: Self.roundState, callStates: ["call-1": Self.callState])))
        #expect(!requests[0].contains(.reasoning(Self.reasoning)))
    }

    private static func made(_ context: @Sendable () async throws -> TurnContext) async throws(AgentRuntimeError)
        -> TurnContext
    {
        do {
            return try await context()
        } catch {
            throw .infrastructureFailure("\(error)")
        }
    }
}

/// A model that makes a round of one call, then answers out of shape; asked again, it answers.
private final class MakesARound: ModelEndpoint, Sendable {
    let model = "test/fake"
    let effectiveContextWindow: Int? = 16_384
    let requests = Mutex<[[ModelEntry]]>([])

    func stream<Input: Sendable, Output: Codable & Sendable & Generable>(
        request: ModelRequest<Input>, tools: [AnyTool], authority: any Authority, generating: Output.Type,
        purpose: ModelRequestPurpose
    ) -> AsyncStream<ModelEvent<Output>> where Output.PartiallyGenerated: Sendable {
        let attempt = requests.withLock { requests in
            requests.append(request.entries)
            return requests.count
        }
        return AsyncStream { continuation in
            Task {
                if attempt == 1 {
                    let (reply, answer) = ToolReply.awaiting()
                    continuation.yield(.toolCall(ModelToolCall(call: ToolRoundsTests.call, reply: reply)))
                    _ = await answer.first { _ in true }
                    continuation.yield(.toolRound(ToolRoundsTests.round))
                    continuation.yield(.failed(.answerOutOfShape(written: "seven")))
                } else {
                    do {
                        continuation.yield(.generated(try Output(GeneratedContent("It's 7 degrees."))))
                    } catch {
                        continuation.yield(.failed(.invalidResponse("\(error)")))
                    }
                }
                continuation.finish()
            }
        }
    }
}

/// The agent's journal: its events, and the history they make.
private actor Journal {
    private(set) var events: [AgentEvent] = []
    private(set) var history = AgentHistory()

    func record(_ event: AgentEvent) {
        events.append(event)
        if case .history(let change) = event, let next = try? history.applying(change) { history = next }
    }
}

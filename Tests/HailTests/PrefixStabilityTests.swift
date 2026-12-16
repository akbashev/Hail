import AnyLanguageModel
import Foundation
import HailCore
import Testing

@testable import HailAgentRuntime

@Suite("Prompt prefix stability")
struct PrefixStabilityTests {
    private let agentID = AgentID(role: Role("scout"), contextID: .main)

    private func prompt(_ content: String) throws -> ModelEntry {
        .prompt(try Content(content))
    }

    private func response(_ content: String) throws -> ModelEntry {
        .response(try Content(content))
    }

    @Test("a call that finished meanwhile arrives in the open turn's input, never as a message of its own")
    func arrivalsJoinTheInput() throws {
        let call = ToolCall(id: "c1", name: "timer", arguments: GeneratedContent(properties: [:]))
        let request = PreparedRequest(
            prefix: [try prompt("sys")], history: [try response("previous")], openTurn: [try prompt("current")]
        )
        .receiving([Arrival(call: call, output: .text("rang"))])

        #expect(request.entries.count == 3)
        guard case .prompt(let input)? = request.entries.last else {
            Issue.record("Expected the request to end with the open turn's input")
            return
        }
        #expect(input.asText == "current\ntimer finished meanwhile: rang")
    }

    @Test("a fold changes the prefix and history, and the open turn's input stays last")
    func foldKeepsOpenTurnLast() throws {
        let earlier = TurnID()
        var history = AgentHistory()
        for (id, text) in [(earlier, "earlier"), (TurnID(), "current")] {
            history = try history.applying(
                .received(
                    .init(content: try Content(text), at: Date(timeIntervalSince1970: 1)),
                    turn: id))
            if id == earlier {
                history = try history.applying(
                    .replied(.init(content: try Content("done"), at: Date(timeIntervalSince1970: 1))))
            }
        }
        let folded = try history.applying(
            .compacted(
                .init(context: GeneratedContent("summary"), report: GeneratedContent("summary")),
                through: .after(earlier), kept: .none))

        let before = assembleStandardPrompt(try context(history))
        let after = assembleStandardPrompt(try context(folded))

        #expect(before.openTurn.count == after.openTurn.count)
        #expect(after.history.isEmpty)
        guard case .prompt(let last)? = after.entries.last else {
            Issue.record("Expected the request to end with the open turn's input")
            return
        }
        #expect(last.asText == "current")
    }

    private func context(_ history: AgentHistory) throws -> PromptContext {
        PromptContext(
            agentID: agentID,
            definition: AgentDefinition(role: agentID.role, behavior: .init(systemPrompt: "sys")),
            models: NonEmpty<[Model]>(Model(id: try AgentModel("test/fake"), abilities: [.text])),
            history: history,
            contextManifest: ContextManifest(items: [])
        )
    }
}

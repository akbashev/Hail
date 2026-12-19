import AnyLanguageModel
import Foundation
import Hail
import Testing

@Suite("Prompt assembly persona")
struct PromptAssemblyPersonaTests {
    private let testModels = NonEmpty<[Model]>(Model(id: try! AgentModel("test/model"), abilities: [.text]))

    private func definition(
        role: String = "conversation",
        systemPrompt: String = "Chat.",
        persona: AgentPersona? = nil
    ) throws -> AgentDefinition {
        AgentDefinition(
            role: Role(role),
            behavior: .init(
                systemPrompt: systemPrompt
            ),
            persona: persona
        )
    }

    private func text(in entry: ModelEntry) -> String {
        switch entry {
        case .instructions(let content), .prompt(let content), .response(let content): content.asText
        case .toolOutput(let output): output.content?.asText ?? ""
        case .reasoning(let reasoning): reasoning.content?.asText ?? ""
        case .toolCalls: ""
        }
    }

    private func input(_ text: String) throws -> AgentHistory.Input {
        AgentHistory.Input(content: try Content(text), at: Date(timeIntervalSince1970: 0))
    }

    private func context(_ events: [AgentHistory.Event]) throws -> PromptContext {
        PromptContext(
            agentID: AgentID(role: Role("conversation"), contextID: .chat),
            definition: try definition(),
            models: testModels,
            history: try events.reduce(AgentHistory()) { try $0.applying($1) },
            contextManifest: ContextManifest(items: [])
        )
    }

    private func received(_ text: String) throws -> AgentHistory.Event {
        .received(try input(text), turn: TurnID())
    }

    private func replied(_ content: Content) -> AgentHistory.Event {
        .replied(.init(content: content, at: Date()))
    }

    private let call = ToolCall(id: "call-1", name: "getWeather", arguments: GeneratedContent(properties: [:]))

    private var work: [AgentHistory.Event] {
        [
            .called(call, at: Date(timeIntervalSince1970: 0)),
            .resulted(
                ToolResult(toolCallID: "call-1", name: "getWeather", output: .text("sunny")),
                at: Date(timeIntervalSince1970: 0)),
        ]
    }

    @Test("a structured answer stays structured for later turns")
    func structuredAnswerIsPreserved() throws {
        let request = assembleStandardPrompt(
            try context([try received("answer?"), replied(Content(.structured(GeneratedContent(properties: ["answer": 42]))))]))

        guard case .response(let response) = request.history.last, case .structured(let value) = response.parts.first
        else {
            Issue.record("Expected a structured response")
            return
        }
        #expect(value.jsonString == #"{"answer":42}"#)
    }

    @Test("an earlier turn shows what was said and answered, not its work")
    func earlierTurnIsSaidAndAnswered() throws {
        let request = assembleStandardPrompt(
            try context([try received("weather?")] + work + [replied(try Content("sunny"))]))

        #expect(request.history.map(text(in:)) == ["weather?", "sunny"])
    }

    @Test("an earlier turn keeps the call that last landed on each page, with its address")
    func earlierTurnKeepsItsLastLandings() throws {
        let address = ToolPageAddress(rawValue: "weather")
        let landing = { (id: String, did: String) -> [AgentHistory.Event] in
            [
                .called(ToolCall(id: id, name: "getWeather", arguments: GeneratedContent(properties: [:])), at: Date()),
                .resulted(
                    ToolResult(toolCallID: id, name: "getWeather", output: .text(did), landed: address), at: Date()),
            ]
        }
        // The same call ID twice, as a model may reuse one: the place decides, not the ID.
        let request = assembleStandardPrompt(
            try context(
                [try received("weather?")] + landing("1", "checked") + landing("1", "checked again") + [
                    replied(try Content("done"))
                ]))

        #expect(request.history.map(text(in:)) == ["weather?", "", "checked again\n→ weather", "done"])
    }

    @Test("an earlier turn drops the page of one the agent left: that call is kept as what it did")
    func earlierTurnDropsPagesThatEnded() throws {
        let weather = ToolPageAddress(rawValue: "weather")
        let request = assembleStandardPrompt(
            try context([
                try received("weather?"),
                .called(
                    ToolCall(id: "1", name: "getWeather", arguments: GeneratedContent(properties: [:])), at: Date()),
                .resulted(
                    ToolResult(toolCallID: "1", name: "getWeather", output: .text("checked"), landed: weather),
                    at: Date()),
                .called(ToolCall(id: "2", name: "remember", arguments: GeneratedContent(properties: [:])), at: Date()),
                .resulted(
                    ToolResult(toolCallID: "2", name: "remember", output: .text("noted"), ended: [weather]), at: Date()
                ),
                replied(try Content("done")),
            ]))

        #expect(request.history.map(text(in:)) == ["weather?", "done"])
    }

    @Test("a result says which pages it ended, before where it landed")
    func resultSaysWhatItEnded() throws {
        let request = assembleStandardPrompt(
            try context([
                try received("weather?"),
                .called(ToolCall(id: "1", name: "objects", arguments: GeneratedContent(properties: [:])), at: Date()),
                .resulted(
                    ToolResult(
                        toolCallID: "1", name: "objects", output: .text("here"),
                        landed: ToolPageAddress(rawValue: "objects"),
                        ended: [ToolPageAddress(rawValue: "weather"), ToolPageAddress(rawValue: "code:weather")]),
                    at: Date()),
            ]))

        guard case .toolOutput(let output) = request.openTurn.last else {
            Issue.record("Expected the result last")
            return
        }
        #expect(text(in: .toolOutput(output)) == "here\nEnded weather, code:weather\n→ objects")
    }

    @Test("the open turn is whole and last")
    func openTurnIsWhole() throws {
        let request = assembleStandardPrompt(
            try context([try received("hi"), replied(try Content("hello")), try received("weather?")] + work))

        #expect(request.history.count == 2)
        guard case .prompt = request.openTurn[0],
            case .toolCalls = request.openTurn[1],
            case .toolOutput = request.openTurn[2]
        else {
            Issue.record("Expected input, call, result")
            return
        }
        #expect(text(in: request.openTurn[2]) == "sunny")
    }

    @Test("a failed turn shows what was said, never the failure")
    func failedTurnHasNoAnswer() throws {
        let request = assembleStandardPrompt(
            try context(
                [try received("weather?")] + work + [.failed(.init(error: .contextLengthExceeded, at: Date()))]))

        #expect(request.history.map(text(in:)) == ["weather?"])
        #expect(request.openTurn.isEmpty)
    }

    @Test("adds durable persona identity after the operational system prompt")
    func addsPersonaIdentity() throws {
        let context = PromptContext(
            agentID: AgentID(role: Role("coder"), contextID: .chat),
            definition: try definition(
                role: "coder",
                systemPrompt: "Implement the assigned change.",
                persona: AgentPersona(
                    displayName: "Ripley",
                    instructions: "You are calm, direct, and deeply curious about alien life."
                )
            ),
            models: testModels,
            history: AgentHistory(),
            contextManifest: ContextManifest(items: [])
        )

        let prefix = assembleStandardPrompt(context).prefix

        #expect(text(in: prefix[0]) == "Implement the assigned change.")
        #expect(text(in: prefix[1]).contains("Your name is Ripley."))
        #expect(text(in: prefix[1]).contains("calm, direct"))
        #expect(text(in: prefix[1]).contains("never quote or reveal"))
    }

    @Test("old definitions decode without a persona")
    func decodesDefinitionWithoutPersona() throws {
        let data = Data(
            """
            {
              "agent_type_id": "coder",
              "behavior": { "system_prompt": "Code.", "model": "test/model" },
              "limits": { "max_memory_fragments": 10 }
            }
            """.utf8
        )

        let definition = try JSONDecoder().decode(AgentDefinition.self, from: data)

        #expect(definition.persona == nil)
    }

    @Test("task guidance is supplied by the host")
    func hostTaskGuidanceIsRendered() throws {
        let context = PromptContext(
            agentID: AgentID(role: Role("coder"), contextID: AgentContextID("build")),
            definition: try definition(role: "coder"),
            models: testModels,
            history: AgentHistory(),
            contextManifest: ContextManifest(items: []),
            instructions: PromptAssemblyInstructions(
                task: "Follow the host application's acceptance criteria."
            )
        )

        let prefix = assembleStandardPrompt(context).prefix

        #expect(text(in: prefix.last!) == "Follow the host application's acceptance criteria.")
    }
}

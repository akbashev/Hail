import AnyLanguageModel
import HailCore
import ScopedEffect
import Testing

@testable import HailModelRuntime

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

@Suite("AnyLanguageModel endpoint")
struct AnyLanguageModelEndpointTests {
    @Generable
    struct EffectInput: Sendable {
        let message: String
    }

    private struct EffectTool: HailCore.Tool {
        let name = "effect_test"
        let description = "Tests the AnyLanguageModel tool bridge."

        func effect(for input: EffectInput) throws -> ClockEffect {
            ClockEffect()
        }

        func run(_ input: EffectInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>)
            async throws -> CallReturn
        {
            .text(input.message)
        }
    }

    private struct OtherTool: HailCore.Tool {
        let name = "other_tool"
        let description = "Offered after the first call."

        func effect(for input: EffectInput) throws -> ClockEffect {
            ClockEffect()
        }

        func run(_ input: EffectInput, in scope: borrowing ToolScope<Never>, token: borrowing EffectToken<ClockEffect>)
            async throws -> CallReturn
        {
            .text(input.message)
        }
    }

    /// Answers a tool call as the agent's session does: with the call's result, and the tools the
    /// session offers now.
    private static func answer(_ toolCall: ModelToolCall, with text: String, offering tools: [AnyTool]) {
        toolCall.reply.give(
            ToolAnswer(
                result: ToolResult(toolCallID: toolCall.call.id, name: toolCall.call.name, output: .text(text)),
                tools: tools
            ))
    }

    @Test("plain text streaming preserves typed snapshots and deltas")
    func plainTextStreamingForwardsTypedEvents() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: SnapshotLanguageModel(snapshots: ["hel", "hello"]),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )

        let entries: [ModelEntry] = [
            .prompt(try Content("hello"))
        ]
        var events: [ModelEvent<String>] = []
        for await event in endpoint.stream(
            request: ModelRequest(input: "hello", entries: entries),
            tools: [],
            authority: FullAuthority(),
            generating: String.self,
            purpose: .generation
        ) {
            events.append(event)
        }

        #expect(
            events.map(describe) == [
                "status Generating", "partial hel", "partial hello", "generated hello",
            ]
        )
    }

    @Test("prose for a reply of one text property is that property")
    func proseForOneTextPropertyIsThatProperty() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: ProseLanguageModel(text: "It's sunny."),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )
        var events: [ModelEvent<Forecast>] = []
        for await event in endpoint.stream(
            request: ModelRequest(
                input: "hello", entries: [.prompt(try Content("hello"))]),
            tools: [],
            authority: FullAuthority(),
            generating: Forecast.self,
            purpose: .generation
        ) {
            events.append(event)
        }

        guard case .generated(let forecast)? = events.last else {
            Issue.record("Expected the prose as the reply, got \(events.map { String(describing: $0) })")
            return
        }
        #expect(forecast.text == "It's sunny.")
    }

    /// A model that doesn't fill in the reply but writes it as JSON text, bare or in a Markdown
    /// fence, still replied: the JSON is the reply, not text holding it.
    @Test("a reply written as JSON, bare or in a Markdown fence, is that JSON")
    func aReplyWrittenAsJSONIsItsJSON() async throws {
        for (fenced, expected) in [
            ("```json\n{\"text\": \"It's sunny.\"}\n```", "It's sunny."),
            ("```\n{\"text\": \"It's \\\"sunny\\\".\"}\n```\n", "It's \"sunny\"."),
            (
                "{\"text\":\"Removed — the **object** is gone.\\n\\nNothing else was tied to it.\"}",
                "Removed — the **object** is gone.\n\nNothing else was tied to it."
            ),
            ("\n {\"text\": \"It's sunny.\"} \n", "It's sunny."),
            // Its lines broken as prose's are, inside the string, where JSON escapes them.
            (
                "{\"text\":\"Done.\n\nWhat it gives you\n- forecast(for:)\tby place\"}",
                "Done.\n\nWhat it gives you\n- forecast(for:)\tby place"
            ),
        ] {
            let endpoint = AnyLanguageModelEndpoint(
                languageModel: ProseLanguageModel(text: fenced),
                modelIdentifier: "test",
                temperature: 0,
                failures: .swiftErrors
            )
            var events: [ModelEvent<Forecast>] = []
            for await event in endpoint.stream(
                request: ModelRequest(
                    input: "hello", entries: [.prompt(try Content("hello"))]),
                tools: [],
                authority: FullAuthority(),
                generating: Forecast.self,
                purpose: .generation
            ) {
                events.append(event)
            }
            guard case .generated(let forecast)? = events.last else {
                Issue.record("Expected the JSON's reply, got \(events.map { String(describing: $0) })")
                continue
            }
            #expect(forecast.text == expected)
        }
    }

    @Test("prose for a reply of more than its text ends as an answer out of shape, with what it wrote")
    func aTypedRequestAnsweredInProseIsOutOfShape() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: ProseLanguageModel(text: "It's sunny."),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )
        var events: [ModelEvent<DetailedForecast>] = []
        for await event in endpoint.stream(
            request: ModelRequest(
                input: "hello", entries: [.prompt(try Content("hello"))]),
            tools: [],
            authority: FullAuthority(),
            generating: DetailedForecast.self,
            purpose: .generation
        ) {
            events.append(event)
        }

        guard case .failed(.answerOutOfShape(let written))? = events.last else {
            Issue.record("Expected an answer out of shape, got \(events.map { String(describing: $0) })")
            return
        }
        #expect(written == "It's sunny.")
    }

    @Test("a request's reasoning override reaches the options through the endpoint's switch")
    func reasoningOverrideReachesOptions() async throws {
        let recorded = RecordedOptions()
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: OptionsRecordingLanguageModel(recorded: recorded),
            modelIdentifier: "test",
            temperature: 0.5,
            reasoningSwitch: .init { thinking, options in
                options.temperature = thinking == .enabled ? 1 : 0
            },
            failures: .swiftErrors
        )
        let entries: [ModelEntry] = [.prompt(try Content("hello"))]
        for reasoning in [ModelReasoningOverride.enabled, .disabled, .providerDefault] {
            for await _ in endpoint.stream(
                request: ModelRequest(input: "hello", entries: entries, reasoning: reasoning),
                tools: [],
                authority: FullAuthority(),
                generating: String.self,
                purpose: .generation
            ) {}
        }
        #expect(await recorded.temperatures == [1, 0, 0.5])
    }

    /// An answer takes as much as the model's answer size; none said, as much as where it runs lets
    /// it, as Hail sets no size of its own.
    @Test("an answer may take the model's answer size, and with none, what the provider gives it")
    func anAnswerTakesTheModelsAnswerSize() async throws {
        let entries: [ModelEntry] = [.prompt(try Content("hello"))]
        for (answerSize, asked) in [(128_000, 128_000), (nil, nil)] as [(Int?, Int?)] {
            let recorded = RecordedOptions()
            let endpoint = AnyLanguageModelEndpoint(
                languageModel: OptionsRecordingLanguageModel(recorded: recorded),
                modelIdentifier: "test",
                temperature: 0.5,
                answerSize: answerSize,
                failures: .swiftErrors
            )
            for await _ in endpoint.stream(
                request: ModelRequest(input: "hello", entries: entries),
                tools: [],
                authority: FullAuthority(),
                generating: String.self,
                purpose: .generation
            ) {}
            #expect(await recorded.answerSizes == [asked])
        }
    }

    /// Ollama's cloud refuses an answer size above the model's own most, which it doesn't say, so
    /// it's sent none there.
    @Test("an Ollama model answers within the window it's given, and otherwise as long as Ollama lets it")
    func ollamaAnswersWithinItsWindow() {
        let server = URL(string: "http://127.0.0.1:11434")!
        let given = AnyLanguageModelEndpoint.ollama(
            model: "llama", baseURL: server, temperature: 0, context: .given(8192))
        let own = AnyLanguageModelEndpoint.ollama(
            model: "llama", baseURL: server, temperature: 0, context: .own(262_144))
        let unknown = AnyLanguageModelEndpoint.ollama(model: "llama", baseURL: server, temperature: 0)
        #expect(given.answerSize == 8192)
        #expect(own.answerSize == nil)
        #expect(unknown.answerSize == nil)
    }

    /// A request whose model thinks its whole length without answering is asked again without
    /// thinking, whoever asks it; one that still doesn't answer fails as one that thought past its
    /// answer.
    @Test("a request that answers nothing is asked again without thinking")
    func aRequestThatAnswersNothingIsAskedAgainWithoutThinking() async throws {
        let entries: [ModelEntry] = [.prompt(try Content("hello"))]
        for (answersWithoutThinking, ending) in [(true, "generated ok"), (false, "failed thoughtPastAnswer")] {
            let recorded = RecordedOptions()
            let endpoint = AnyLanguageModelEndpoint(
                languageModel: GoingRoundLanguageModel(
                    recorded: recorded, answersWithoutThinking: answersWithoutThinking),
                modelIdentifier: "test",
                temperature: 0.5,
                // Thinking on is temperature 1 to the model, off is 0.
                reasoningSwitch: .init { thinking, options in
                    options.temperature = thinking == .enabled ? 1 : 0
                },
                failures: .swiftErrors
            )
            var events: [String] = []
            for await event in endpoint.stream(
                request: ModelRequest(input: "hello", entries: entries, reasoning: .enabled),
                tools: [],
                authority: FullAuthority(),
                generating: String.self,
                purpose: .generation
            ) {
                events.append(describe(event))
            }
            #expect(events.last == ending)
            #expect(await recorded.temperatures == [1, 0])
        }
    }

    /// A request whose answer reached its token limit is cut short, not answered: it's asked again
    /// as one that wrote nothing is. Nothing says an answer is cut short but that it took all the
    /// tokens its request let it, whether what's written of it is given or can't be read.
    @Test(
        "a request whose answer reached its token limit is asked again without thinking",
        arguments: [false, true], [false, true])
    func aRequestCutShortIsAskedAgainWithoutThinking(unreadable: Bool, atTheWindow: Bool) async throws {
        let entries: [ModelEntry] = [.prompt(try Content("hello"))]
        for (answersWithoutThinking, ending) in [(true, "generated ok"), (false, "failed thoughtPastAnswer")] {
            let recorded = RecordedOptions()
            let endpoint = AnyLanguageModelEndpoint(
                languageModel: GoingRoundLanguageModel(
                    recorded: recorded, answersWithoutThinking: answersWithoutThinking,
                    cutShort: "Now I'll write the wrapper.", unreadable: unreadable,
                    // With its request, the answer fills a window of 64: no limit of its own is set.
                    fills: atTheWindow ? 63 : 0),
                modelIdentifier: "test",
                temperature: 0.5,
                effectiveContextWindow: atTheWindow ? 64 : nil,
                answerSize: atTheWindow ? nil : 64,
                // Thinking on is temperature 1 to the model, off is 0.
                reasoningSwitch: .init { thinking, options in
                    options.temperature = thinking == .enabled ? 1 : 0
                },
                failures: .swiftErrors
            )
            var events: [String] = []
            for await event in endpoint.stream(
                request: ModelRequest(input: "hello", entries: entries, reasoning: .enabled),
                tools: [],
                authority: FullAuthority(),
                generating: String.self,
                purpose: .generation
            ) {
                events.append(describe(event))
            }
            #expect(events.last == ending)
            #expect(await recorded.temperatures == [1, 0])
        }
    }

    @Test("text before a tool call isn't an answer: a model that writes nothing after its call fails")
    func textBeforeACallIsNotAnAnswer() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: ToolCallingLanguageModel(narration: ["Let me fix it."], answersAfterCall: false),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )
        var last: ModelEvent<String>?
        for await event in endpoint.stream(
            request: ModelRequest(
                input: "fix it", entries: [.prompt(try Content("fix it"))]),
            tools: [AnyTool(EffectTool())],
            authority: FullAuthority(),
            generating: String.self,
            purpose: .generation
        ) {
            if case .toolCall(let toolCall) = event {
                Self.answer(toolCall, with: "saved", offering: [AnyTool(EffectTool())])
            }
            last = event
        }
        guard case .failed(.thoughtPastAnswer) = last else {
            Issue.record(
                "Expected the request to fail, not to answer with its text before the call: \(String(describing: last))"
            )
            return
        }
    }

    /// A call goes to the agent's session; the model goes on with the session's answer in the same
    /// request, and sees the tools the session offers after it.
    @Test("a tool call goes to the agent's session, and the request goes on with its answer")
    func toolCallsGoToTheSessionAndTheRequestGoesOn() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: ToolCallingLanguageModel(),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )
        let entries: [ModelEntry] = [
            .prompt(try Content("use the tool"))
        ]
        var requested: [ModelToolCall] = []
        var generated: String?
        for await event in endpoint.stream(
            request: ModelRequest(input: "use the tool", entries: entries),
            tools: [AnyTool(EffectTool())],
            authority: FullAuthority(),
            generating: String.self,
            purpose: .generation
        ) {
            switch event {
            case .toolCall(let toolCall):
                requested.append(toolCall)
                Self.answer(toolCall, with: "the answer", offering: [AnyTool(EffectTool()), AnyTool(OtherTool())])
            case .generated(let value):
                generated = value
            default:
                break
            }
        }

        #expect(requested.map(\.call.id) == ["call-1"])
        #expect(requested.first?.call.name == "effect_test")
        #expect(generated == "the answer; now offered: effect_test, other_tool")
    }

    /// A request must answer a prompt: tool outputs are never followed by a new request.
    @Test("a request that doesn't end with a prompt fails, instead of sending an empty one")
    func requestWithoutPromptFails() async throws {
        let endpoint = AnyLanguageModelEndpoint(
            languageModel: SnapshotLanguageModel(snapshots: ["unused"]),
            modelIdentifier: "test",
            temperature: 0,
            failures: .swiftErrors
        )
        let entries: [ModelEntry] = [
            .prompt(try Content("use the tool")),
            .toolOutput(ToolOutputEntry(callID: "call-1", toolName: "effect_test", content: try Content("done"))),
        ]
        var failed = false
        for await event in endpoint.stream(
            request: ModelRequest(input: "use the tool", entries: entries),
            tools: [],
            authority: FullAuthority(),
            generating: String.self,
            purpose: .generation
        ) {
            if case .failed = event { failed = true }
        }
        #expect(failed)
    }
}

@Generable
private struct Forecast: Codable {
    let text: String
}

@Generable
private struct DetailedForecast: Codable {
    let text: String
    let degrees: Int
}

@Generable
private struct Choice: Codable {
    @Guide(.anyOf(["yes", "no"]))
    let answer: String
}

@Generable
private struct Maybe: Codable {
    let text: String?
}

/// Which replies plain text can be: one text property it must have, any text.
@Test("a reply of one required text property is the only one plain text can be")
func soleTextPropertyIsOnlyOneRequiredFreeText() {
    #expect(Forecast.generationSchema.soleTextProperty == "text")
    #expect(DetailedForecast.generationSchema.soleTextProperty == nil)
    #expect(Choice.generationSchema.soleTextProperty == nil)
    #expect(Maybe.generationSchema.soleTextProperty == nil)
    #expect(String.generationSchema.soleTextProperty == nil)
}

/// A model that answers in prose whatever it's asked for.
private struct ProseLanguageModel: LanguageModel {
    let text: String

    func respond<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) async throws -> LanguageModelSession.Response<Content> where Content: Generable {
        fatalError("The streaming test should not call respond")
    }

    func streamResponse<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) -> sending LanguageModelSession.ResponseStream<Content> where Content: Generable {
        let text = text
        let stream = AsyncThrowingStream<LanguageModelSession.ResponseStream<Content>.Snapshot, any Error> {
            continuation in
            continuation.yield(
                .init(
                    content: try! Content.PartiallyGenerated(GeneratedContent(properties: [:])),
                    rawContent: GeneratedContent(text)
                )
            )
            continuation.finish()
        }
        return LanguageModelSession.ResponseStream(stream: stream)
    }
}

private struct SnapshotLanguageModel: LanguageModel {
    let snapshots: [String]

    func respond<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) async throws -> LanguageModelSession.Response<Content> where Content: Generable {
        fatalError("The streaming test should not call respond")
    }

    func streamResponse<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) -> sending LanguageModelSession.ResponseStream<Content> where Content: Generable {
        let stream = AsyncThrowingStream<LanguageModelSession.ResponseStream<Content>.Snapshot, any Error> {
            continuation in
            for text in snapshots {
                guard type == String.self else {
                    fatalError("Unsupported test output")
                }
                let content = text as! Content
                continuation.yield(
                    .init(
                        content: content.asPartiallyGenerated(),
                        rawContent: GeneratedContent(text)
                    )
                )
            }
            continuation.finish()
        }
        return LanguageModelSession.ResponseStream(stream: stream)
    }
}

private struct ToolCallingLanguageModel: LanguageModel {
    /// Text streamed before the tool call, as cumulative snapshots.
    var narration: [String] = []
    /// Whether it writes anything once the call is answered.
    var answersAfterCall = true

    func respond<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) async throws -> LanguageModelSession.Response<Content> where Content: Generable {
        fatalError("The streaming test should not call respond")
    }

    func streamResponse<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) -> sending LanguageModelSession.ResponseStream<Content> where Content: Generable {
        let stream = AsyncThrowingStream<LanguageModelSession.ResponseStream<Content>.Snapshot, any Error> {
            continuation in
            let task = Task {
                guard type == String.self else {
                    fatalError("Unsupported test output")
                }
                for text in narration {
                    continuation.yield(
                        .init(
                            content: (text as! Content).asPartiallyGenerated(),
                            rawContent: GeneratedContent(text),
                            transcriptEntries: []
                        )
                    )
                }
                let call = Transcript.ToolCall(
                    id: "call-1",
                    toolName: "effect_test",
                    arguments: GeneratedContent(properties: ["message": "hello"])
                )
                await session.toolExecutionDelegate?.didGenerateToolCalls([call], in: session)
                // Goes on with the decided output, in the same request, with the tools resolved again.
                guard
                    case .provideOutput(let segments)? = await session.toolExecutionDelegate?.toolCallDecision(
                        for: call, in: session)
                else {
                    continuation.finish()
                    return
                }
                guard answersAfterCall else {
                    // The round's snapshot, as a provider gives one after its calls are answered.
                    let text = narration.last ?? ""
                    continuation.yield(
                        .init(
                            content: (text as! Content).asPartiallyGenerated(),
                            rawContent: GeneratedContent(text),
                            transcriptEntries: [.toolCalls(.init([call]))]
                        )
                    )
                    continuation.finish()
                    return
                }
                let output = segments.map(\.description).joined()
                let offered = session.resolvedRequestContext().tools.map(\.name).sorted().joined(separator: ", ")
                let text = "\(output); now offered: \(offered)"
                continuation.yield(
                    .init(
                        content: (text as! Content).asPartiallyGenerated(),
                        rawContent: GeneratedContent(text),
                        transcriptEntries: [.toolCalls(.init([call]))]
                    )
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return LanguageModelSession.ResponseStream(stream: stream)
    }
}

private actor RecordedOptions {
    private(set) var temperatures: [Double?] = []
    private(set) var answerSizes: [Int?] = []
    func record(_ options: GenerationOptions) {
        temperatures.append(options.temperature)
        answerSizes.append(options.maximumResponseTokens)
    }
}

/// Answers "ok", recording the options of each request.
private struct OptionsRecordingLanguageModel: LanguageModel {
    let recorded: RecordedOptions

    func respond<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) async throws -> LanguageModelSession.Response<Content> where Content: Generable {
        fatalError("The streaming test should not call respond")
    }

    func streamResponse<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) -> sending LanguageModelSession.ResponseStream<Content> where Content: Generable {
        let recorded = recorded
        let stream = AsyncThrowingStream<LanguageModelSession.ResponseStream<Content>.Snapshot, any Error> {
            continuation in
            let task = Task {
                await recorded.record(options)
                let content = "ok" as! Content
                continuation.yield(
                    .init(
                        content: content.asPartiallyGenerated(), rawContent: GeneratedContent("ok"),
                        transcriptEntries: []))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return LanguageModelSession.ResponseStream(stream: stream)
    }
}

/// A model event as a test reads it: events carry a reply for tool calls, so they aren't values
/// to compare.
private func describe(_ event: ModelEvent<String>) -> String {
    switch event {
    case .activity(.status(let content)): "status \(text(content))"
    case .activity(.reasoningDelta(let content)): "reasoning \(text(content))"
    case .partialUpdated(let content): "partial \(text(content))"
    case .added(_, let index): "added at \(index)"
    case .generated(let value): "generated \(value)"
    case .toolCall(let toolCall): "call \(toolCall.call.name)"
    case .usage: "usage"
    case .contextUsage: "context usage"
    case .toolRound(let round): "round from \(round.firstCallID)"
    case .failed(let error): "failed \(error)"
    }
}

private func text(_ content: GeneratedContent) -> String {
    if case .string(let value) = content.kind { return value }
    return content.jsonString
}

/// A model that goes round its thoughts with thinking on, answering nothing, and answers with it
/// off, when `answersWithoutThinking`.
private struct GoingRoundLanguageModel: LanguageModel {
    let recorded: RecordedOptions
    let answersWithoutThinking: Bool
    /// What it writes, thinking, before its answer reaches its token limit: none, it writes nothing.
    var cutShort: String? = nil
    /// Whether what's cut short can't be read, so the model throws as it reaches its limit.
    var unreadable = false
    /// How many tokens what's cut short took, when its request set it no limit.
    var fills = 0

    func respond<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) async throws -> LanguageModelSession.Response<Content> where Content: Generable {
        fatalError("The streaming test should not call respond")
    }

    func streamResponse<Content>(
        within session: LanguageModelSession,
        to prompt: Prompt,
        generating type: Content.Type,
        includeSchemaInPrompt: Bool,
        options: GenerationOptions
    ) -> sending LanguageModelSession.ResponseStream<Content> where Content: Generable {
        let recorded = recorded
        let answering = options.temperature == 0 && answersWithoutThinking
        let answer = answering ? "ok" : cutShort ?? ""
        // Cut short, the answer has taken all the tokens its request let it: nothing else says so.
        let used = !answering && cutShort != nil ? options.maximumResponseTokens ?? fills : 1
        let unreadable = unreadable && !answering
        let stream = AsyncThrowingStream<LanguageModelSession.ResponseStream<Content>.Snapshot, any Error> {
            continuation in
            let task = Task {
                await recorded.record(options)
                let content = answer as! Content
                let snapshot = LanguageModelSession.ResponseStream<Content>.Snapshot(
                    content: content.asPartiallyGenerated(), rawContent: GeneratedContent(answer),
                    transcriptEntries: [],
                    usage: .init(
                        input: .init(totalTokenCount: 1, cachedTokenCount: 0),
                        output: .init(totalTokenCount: used, reasoningTokenCount: 0)))
                continuation.yield(snapshot)
                if unreadable {
                    continuation.finish(
                        throwing: LanguageModelSession.GenerationError.decodingFailure(
                            .init(debugDescription: "The reply isn't complete (length).")))
                } else {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return LanguageModelSession.ResponseStream(stream: stream)
    }
}

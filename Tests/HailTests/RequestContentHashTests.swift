import AnyLanguageModel
import Hail
import Testing

@Suite("Request content hashing")
struct RequestContentHashTests {
    private func message(_ content: String) throws -> ModelEntry {
        .prompt(try Content(content))
    }

    @Test("identical prefixes produce identical digests")
    func identicalPrefixesMatch() throws {
        let round1 = RequestContentHash.chain(
            tools: [],
            messages: [try message("a"), try message("b")]
        )
        let round2 = RequestContentHash.chain(
            tools: [],
            messages: [try message("a"), try message("b"), try message("c")]
        )

        #expect(round1 == Array(round2.prefix(round1.count)))
    }

    @Test("a changed element diverges the chain from that index on")
    func changeDivergesFromIndex() throws {
        let round1 = RequestContentHash.chain(
            tools: [],
            messages: [try message("a"), try message("b"), try message("c")]
        )
        let round2 = RequestContentHash.chain(
            tools: [],
            messages: [try message("a"), try message("B"), try message("c")]
        )

        #expect(round1[0] == round2[0])
        #expect(round1[1] == round2[1])
        #expect(round1[2] != round2[2])
        #expect(round1[3] != round2[3])
    }

    @Test("tool schemas are the first chain element")
    func toolsAreFirstElement() throws {
        let withTools = RequestContentHash.chain(
            tools: [
                TestToolDefinition.empty(name: "now", description: "clock")
            ],
            messages: [try message("a")]
        )
        let withoutTools = RequestContentHash.chain(tools: [], messages: [try message("a")])

        #expect(withTools[0] != withoutTools[0])
        #expect(withTools[1] != withoutTools[1])
    }
    @Test("a request built again hashes the same")
    func rebuiltRequestsHashTheSame() throws {
        func entries() throws -> [ModelEntry] {
            [
                .instructions(try Content("system")),
                .prompt(try Content("hello")),
                .response(try Content("reply")),
                .toolCalls(ToolCallsEntry(NonEmpty(ToolCall(id: "call-1", name: "tool", arguments: GeneratedContent(properties: [:]))))),
                .toolOutput(ToolOutputEntry(callID: "call-1", toolName: "tool", content: try Content("result"))),
            ]
        }
        #expect(
            RequestContentHash.chain(tools: [], messages: try entries())
                == RequestContentHash.chain(tools: [], messages: try entries()))
    }

    @Test("tool invocation identity remains part of the hash")
    func toolCallIdentityMatters() {
        func call(_ id: String) -> ModelEntry {
            .toolCalls(ToolCallsEntry(NonEmpty(ToolCall(id: id, name: "tool", arguments: GeneratedContent(properties: [:])))))
        }
        #expect(
            RequestContentHash.chain(tools: [], messages: [call("one")])
                != RequestContentHash.chain(tools: [], messages: [call("two")]))
    }
}

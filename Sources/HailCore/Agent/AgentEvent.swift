public import AnyLanguageModel

#if canImport(FoundationEssentials)
    public import FoundationEssentials
#else
    public import Foundation
#endif

public enum AgentEvent: Codable, Sendable {
    case activated(agentID: AgentID)
    /// Something happened in the agent's history.
    case history(AgentHistory.Event)
    /// Durable per-request accounting. Providers may report only a subset of
    /// fields; unknown values remain nil in ``ModelUsage``. These events are
    /// intentionally separate from the agent's history so a dashboard
    /// can project usage without replaying model output.
    case modelUsage(ModelUsage, at: Date)
    /// Durable context occupancy the model's provider reported.
    case contextUsage(ContextUsage, at: Date)
    /// Durable model request lifecycle. The record is intentionally coarse;
    /// streamed narration remains ephemeral through AgentActivity.
    case modelRequestStarted(ModelRequestRecord)
    case modelRequestCompleted(
        id: ModelRequestID,
        usage: ModelUsage?,
        durationMilliseconds: Int,
        at: Date
    )
    case modelRequestFailed(
        id: ModelRequestID,
        error: AgentRuntimeError,
        durationMilliseconds: Int,
        at: Date
    )
    case deactivated(reason: String)
}

/// A tool call the model made, as the agent's history records it.
public struct ToolCall: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    /// Provider-native generated arguments. Hail does not round-trip a tool
    /// call through a JSON string before authorizing or executing it.
    public let arguments: GeneratedContent

    public init(id: String, name: String, arguments: GeneratedContent) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public enum ToolFailureKind: Codable, Sendable, Equatable {
    /// The model supplied arguments that cannot be decoded or validated.
    case invalidArguments
    /// The request was understood but the operation was refused, as the refusal says.
    case rejected(EffectRefusal)
    /// The tool could not currently be reached or configured to run.
    case unavailable
    /// The tool ran into an execution failure that is not otherwise classified.
    case failed
}

public struct ToolResult: Codable, Sendable, Equatable {
    public let toolCallID: String
    public let name: String
    /// What the call did: for one that shows a scope's page, the page, with the tools it offers.
    public let output: ToolOutput
    /// What the call did to a scope: showed its page, or ended it.
    public let scope: ScopeMark?
    public let failureKind: ToolFailureKind?

    public var isError: Bool { failureKind != nil }

    public init(
        toolCallID: String,
        name: String,
        output: ToolOutput,
        scope: ScopeMark? = nil,
        failureKind: ToolFailureKind? = nil
    ) {
        self.toolCallID = toolCallID
        self.name = name
        self.output = output
        self.scope = scope
        self.failureKind = failureKind
    }

    enum CodingKeys: String, CodingKey {
        case toolCallID = "tool_call_id"
        case name
        case output
        case scope
        case failureKind = "failure_kind"
    }
}

/// What a call did to scopes, as its result says: an earlier turn keeps the page each scope still
/// open showed last.
public struct ScopeMark: Codable, Sendable, Equatable {
    /// The scope whose page the result is, as it was then.
    public let shown: ScopeName?
    /// The scopes that ended with this call: one it ended, and those inside it.
    public let ended: [ScopeName]

    public init(shown: ScopeName? = nil, ended: [ScopeName] = []) {
        self.shown = shown
        self.ended = ended
    }
}

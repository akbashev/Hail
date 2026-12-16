# Getting started

Reach an agent by its identity, give it input, and read its typed reply.

## Overview

An agent is a distributed virtual actor. Its ``AgentID`` is its stable address: the agent can be
local, remote, idle, or recovered from its journal, and callers keep using the same identity.

### Reach an agent

```swift
import DistributedCluster
import Hail

let scoutID = AgentID(role: Role("scout"), contextID: AgentContextID("mission-7"))
let scout = try await system.agent(scoutID)
```

The identity is all a caller passes. How the agent is built, its definition, model, tools,
workspace and authority, is the host's policy over that identity, so every caller reaches the same
agent. See <doc:ComposingTheRuntime>.

### Talk to it

`respond` gives the agent its input and waits for the reply. The reply is a `@Generable` type of
your own, generated as structured output:

```swift
@Generable
struct ChatReply: Codable, Sendable {
    let content: String
}

extension ChatReply.PartiallyGenerated: Codable {}

let reply: ChatReply = try await scout.respond(to: "Survey the area and report anything unusual.")
print(reply.content)
```

The input can be any type that says what it reads as to the model
(`ConvertibleToGeneratedContent`); a `String` is one.

### Agents talking to each other

An agent is a distributed actor, so anything that holds one can ask it, including another agent's
code. Either agent may be on another node or activated after being idle; the calls stay the same.

```swift
struct Navigator {
    let brain: Agent
    let scout: Agent

    func investigate() async throws -> ChatReply {
        let report: ChatReply = try await scout.respond(to: "Inspect the signal and report your findings.")
        return try await brain.respond(to: "The scout reported: \(report.content). Decide what we should do next.")
    }
}
```

### Watch a turn

`streamResponse(to:)` gives the turn as it runs, typed, like Foundation Models': the reply so far
as `ChatReply.PartiallyGenerated`, the tools it calls, and the reply. Each update names its turn,
and `collect()` gives the reply.

```swift
let stream = scout.streamResponse(
    to: "Inspect the signal and explain how confident you are.", generating: ChatReply.self)
for try await update in stream {
    if case .toolRequested(let call, _) = update.event {
        print("Scout called:", call.name)
    }
}
let response = try await stream.collect()
print("Scout replied:", response.content.content)
```

A reader that stops reading stops the turn. To say more while it answers, give it a sequence of
inputs: each one opens a turn, or joins the one that's running, which then answers all of it.

```swift
let (inputs, sender) = AsyncStream.makeStream(of: String.self)
let stream = scout.streamResponse(to: inputs, generating: ChatReply.self)
sender.yield("Inspect the signal.")
for try await update in stream {
    if case .toolRequested = update.event { sender.yield("And say how confident you are.") }
    if case .responseRecorded = update.event { sender.finish() }
}
```

Anyone can also follow an agent, whoever started its turns and on whatever node it runs: the agent
is a distributed sequence of its ``AgentActivity``, which carries the reply so far as content, which
a follower that knows the reply's type reads as its partial:

```swift
for try await activity in scout {
    if case .turn(.progress(.partial(let content)), _) = activity {
        let soFar = try ChatReply.PartiallyGenerated(content)
        print(soFar.content ?? "")
    }
}
```

# Models and providers

Where an agent's model runs, how the host configures it, and what happens when a provider fails.

## Overview

Models come through AnyLanguageModel: hosted APIs (OpenAI and OpenAI-compatible servers,
Anthropic, Gemini), local and self-hosted models (Ollama, MLX, llama.cpp, Core ML), and Apple's
Foundation Models. A host can add its own provider by implementing ``ModelEndpoint``, returned from
the runtime's `modelEndpointProvider`.

An ``AgentModel`` names a model where it runs, such as `ollama/qwen3:8b`; its
``AgentModelProvider`` is the where.

### Configuration

Hail reads no provider settings from the environment. Keys, base URLs and what's known about each
model are the host's, given in ``ModelRouterConfiguration``:

```swift
let ollama = URL(string: "http://localhost:11434")!
let router = try ModelRouterConfiguration(
    temperature: 0.7,
    baseURLs: [.ollama: ollama],
    capabilities: .stated([try AgentModel("ollama/qwen3:8b"): try ModelCapabilities(contextSize: 40_960)])
        .filled(from: .reported(by: .ollama(baseURL: ollama, apiKey: nil)))
)
```

``ModelCapabilities`` are what a model can do: how much it takes at once, the reasoning efforts it
takes, and what it can do: text, hear, see, read, talk. They're stated by the host, or reported by the model's
provider, and never guessed. An agent has its models, each a ``Model``: which one, what it can do, the ``ReasoningEffort``
it's asked with and the window it's run with. For anything that needs an ability, the agent uses
the first of its models that has it.

### When a provider fails

Each provider says in its own way why a request failed. Hail reads it where the endpoint is made,
and acts on what it means:

- **Too long for the model's context:** the history is compacted and the request asked again.
- **Busy or rate-limited:** the request waits as the provider's `Retry-After` asks, within a limit,
  and is asked again.
- **Never reached the model:** it's sent again as it was.

Only a request that produced nothing is asked again. Once the model has called tools, those tools
have run, and asking again would run them twice.

### Usage

Each request's ``ModelUsage`` is recorded with it, and ``ContextUsage`` says how much of the model's
window a request filled.

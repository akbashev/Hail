# Hearing and speaking

An agent given audio hears it as its turn opens, and speaks a reply that says it's spoken.

## Overview

An agent hears and speaks with speech models of its own, beside its model, as the host selects
them in ``ModelConfiguration``: what it hears with, `hearing`, and what it speaks with, `voice`.

```swift
ModelConfiguration(
    model: try AgentModel("ollama/qwen3:8b"),
    hearing: try AgentModel("parakeet/v3"),
    voice: try AgentModel("kokoro/en")
)
```

Each runs where its provider can, as an agent's model does: Apple's speech (`apple/…`) on a node
with it, Kokoro and Supertonic (`kokoro/…`, `supertonic/…`) on one built with `OnDeviceVoices`,
Parakeet and Qwen3-ASR (`parakeet/…`, `qwen/…`) on one built with `OnDeviceRecognizers`, and
OpenAI's or a server that copies its audio API (`openai/…`, `ollama/…`) on any node, with the keys
and addresses of ``ModelRouterConfiguration``. A host makes speech models of its own with the
runtime's `speechModelProvider`.

### Give it audio

Audio is input like any other, given to `respond` or `stream`: a recording, such as a voice note, or
someone speaking live.

```swift
let note = AudioRecording(data: voiceNote, format: .ogg, reference: AudioReference(rawValue: fileID))
try await stream.send(note, to: agent)

let live = LiveAudio(source: LiveAudioSource(actorSystem: system, audio: microphone))
try await stream.send(live, to: agent)
```

The turn opens by hearing it. The model reads what was said, and the history keeps it, with the
audio's reference: never the audio. Whoever streams the turn sees what was heard as
`.heard(…)`: live, the words so far as they come, then what was said.

### Hear it spoken

A reply says whether it's spoken: the model chooses, in what it generates, and the reply's type
says which is which by conforming to ``Speakable``.

```swift
@Generable
enum ChatReply: Speakable {
    case speak(String)
    case write(String)

    var speech: Speech {
        switch self {
        case .speak(let text): .say(text)
        case .write: .silent
        }
    }
}
```

A reply is always written. An agent with a voice speaks one that's `.say` too, to whoever streams
its turn: each piece of audio as `.spoken(audio, sentence:)`, with the sentence it speaks, before
the run completes. `respond` gives back the reply only, so nothing is spoken for it.

### Getting models ready

Nothing downloads a speech model while an agent waits for it. A node prepares the speech models
the runtime is given to prepare, `preparingSpeech`, as it starts: those it can run, in the
background.

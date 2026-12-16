// A test may use all of Foundation, on Linux too.
import Foundation
import HailCore
import Testing

/// An agent's models: each with what it can do, and for anything that needs an ability, the first
/// of them that has it.
@Suite("An agent's models")
struct AgentModelsTests {
    private func model(_ id: String, _ abilities: Set<Ability>) throws -> Model {
        Model(id: try AgentModel(id), abilities: abilities)
    }

    @Test("one model that does everything is the model for everything")
    func oneModelDoesEverything() throws {
        let all = try model("openai/gpt-4o-audio-preview", [.text, .hear, .see, .talk])
        let models = NonEmpty<[Model]>(all)

        #expect(models.model(for: .text) == all)
        #expect(models.model(for: .hear) == all)
        #expect(models.model(for: .talk) == all)
        #expect(models.model(for: .read) == nil)
    }

    @Test("each ability is done by the first model that has it, in the order they're preferred")
    func firstModelThatCan() throws {
        let qwen3 = try model("ollama/qwen3", [.text])
        let whisper = try model("openai/whisper-1", [.hear])
        let voice = try model("openai/gpt-4o-mini-tts", [.talk])
        let gemini = try model("gemini/gemini-2.5-flash", [.text, .hear, .see])
        let models = NonEmpty<[Model]>(qwen3, whisper, voice, gemini)

        #expect(models.model(for: .text) == qwen3)
        #expect(models.model(for: .hear) == whisper)
        #expect(models.model(for: .see) == gemini)
        #expect(models.model(for: .talk) == voice)
    }

    @Test("what's said needs the ability its kind takes")
    func partsNeedAbilities() throws {
        let url = try #require(URL(string: "https://media.example/a"))

        #expect(Part.text(try Text("hello")).needs == .text)
        #expect(Part.audio(Media(.m4a, .url(url))).needs == .hear)
        #expect(Part.image(Media(.png, .url(url))).needs == .see)
        #expect(Part.file(Media(FileFormat(MediaType(rawValue: "application/pdf")), .url(url))).needs == .read)
    }

    @Test("a model's window must be positive")
    func windowMustBePositive() throws {
        #expect(throws: NotPositive.self) {
            try Model(id: try AgentModel("ollama/qwen3"), abilities: [.text], contextWindow: 0)
        }
    }
}

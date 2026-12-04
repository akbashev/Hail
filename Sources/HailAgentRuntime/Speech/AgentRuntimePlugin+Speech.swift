import AnySpeechModel
import DistributedCluster
import HailCore
import HailModelRuntime
import Logging
import VirtualActors

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

extension AgentRuntimePlugin {
    /// The runner of `agentID` for its speech model `model`: on a node that model's provider can run
    /// on.
    func speechRunner(for model: AgentModel, of agentID: AgentID) async throws -> Speaking {
        try await Speaking.runner(for: model, of: agentID, on: try running().system)
    }

    /// The speech model `target` names, as this node makes it: the host's, or Hail's own.
    func speechModel(for target: SpeechTarget) async throws -> any SpeechModel {
        let system = try running().system
        if let provided = try await speechModelProvider?(
            SpeechModelRequest(model: target.model, role: target.role, agentID: target.agentID), system)
        {
            return provided
        }
        return try BuiltInSpeech.model(for: target.model, as: target.role, configuration: routerConfiguration)
    }

    /// Prepares, in the background, each speech model to prepare that this node can run: one that
    /// can't be prepared is logged, and its runner says it isn't ready when it's asked.
    func prepareSpeech(on system: ClusterSystem) {
        let tags = HailNodeTags.current
        let preparations = speechPreparations.filter { preparation in
            SpeechNodes(preparation.model.provider).tag.map(tags.contains) ?? true
        }
        guard !preparations.isEmpty else { return }
        let configuration = routerConfiguration
        let log = system.log
        Task {
            for preparation in preparations {
                do {
                    switch try BuiltInSpeech.model(for: preparation.model, as: preparation.role, configuration: configuration) {
                    case let model as any PreparableSpeechModel: try await model.prepare()
                    default: continue
                    }
                    log.info("Prepared speech model", metadata: ["model": "\(preparation.model)"])
                } catch {
                    log.warning(
                        "Couldn't prepare speech model",
                        metadata: ["model": "\(preparation.model)", "error": "\(error)"])
                }
            }
        }
    }
}

/// Hail's own speech models, from their provider and id, made with the node's configuration.
enum BuiltInSpeech {
    static func model(for model: AgentModel, as role: SpeechRole, configuration: ModelRouterConfiguration)
        throws(SpeechRunnerFailure) -> any SpeechModel
    {
        let id = model.id.rawValue
        switch (model.provider, role) {
        case (.apple, .hearing):
            #if canImport(Speech) && canImport(AVFAudio)
                return SystemSpeechTranscriptionModel(locale: id == "default" ? .current : Locale(identifier: id))
            #else
                throw .notConfigured("Apple's speech isn't on this node.")
            #endif
        case (.apple, .voice):
            #if canImport(AVFAudio)
                return SystemSpeechSynthesisModel()
            #else
                throw .notConfigured("Apple's speech isn't on this node.")
            #endif
        case (.parakeet, .hearing):
            #if OnDeviceRecognizers
                switch id {
                case "v3": return ParakeetSpeechTranscriptionModel(variant: .v3)
                case "ultra": return ParakeetSpeechTranscriptionModel(variant: .ultra)
                case "unified": return ParakeetSpeechTranscriptionModel(variant: .unified)
                default: throw .notConfigured("Parakeet has no \(id): v3, ultra or unified.")
                }
            #else
                throw .notConfigured("This node wasn't built with OnDeviceRecognizers.")
            #endif
        case (.qwen, .hearing):
            #if OnDeviceRecognizers
                do {
                    switch id {
                    case "small": return try QwenSpeechTranscriptionModel(variant: .small)
                    case "large": return try QwenSpeechTranscriptionModel(variant: .large)
                    default: throw SpeechRunnerFailure.notConfigured("Qwen has no \(id): small or large.")
                    }
                } catch let failure as SpeechRunnerFailure {
                    throw failure
                } catch {
                    throw .notConfigured(String(describing: error))
                }
            #else
                throw .notConfigured("This node wasn't built with OnDeviceRecognizers.")
            #endif
        case (.kokoro, .voice):
            #if OnDeviceVoices
                switch id {
                case "en": return KokoroSpeechSynthesisModel(language: .english)
                case "zh": return KokoroSpeechSynthesisModel(language: .mandarin)
                case "ja": return KokoroSpeechSynthesisModel(language: .japanese)
                case "es": return KokoroSpeechSynthesisModel(language: .spanish)
                case "fr": return KokoroSpeechSynthesisModel(language: .french)
                default: throw .notConfigured("Kokoro doesn't speak \(id): en, zh, ja, es or fr.")
                }
            #else
                throw .notConfigured("This node wasn't built with OnDeviceVoices.")
            #endif
        case (.supertonic, .voice):
            #if OnDeviceVoices
                do {
                    return try SupertonicSpeechSynthesisModel(language: Language(tag: id))
                } catch {
                    throw .notConfigured(error.description)
                }
            #else
                throw .notConfigured("This node wasn't built with OnDeviceVoices.")
            #endif
        case (.openAI, _):
            guard let key = configuration.apiKeys[.openAI] else { throw .notConfigured("OpenAI needs a key on this node.") }
            return openAICompatible(.openAI(apiKey: key), model: id, as: role)
        case (.ollama, _):
            guard let base = configuration.baseURLs[.ollama] ?? URL(string: "http://localhost:11434") else {
                throw .notConfigured("Ollama has no address on this node.")
            }
            return openAICompatible(
                .compatible(baseURL: base.appending(path: "v1"), apiKey: configuration.apiKeys[.ollama]), model: id, as: role)
        case (let provider, _):
            guard let base = configuration.baseURLs[provider] else {
                throw .notConfigured("\(provider.rawValue) has no address on this node, and isn't a speech provider Hail knows.")
            }
            return openAICompatible(.compatible(baseURL: base, apiKey: configuration.apiKeys[provider]), model: id, as: role)
        }
    }

    private static func openAICompatible(_ endpoint: OpenAIEndpoint, model: String, as role: SpeechRole) -> any SpeechModel {
        switch role {
        case .hearing: OpenAISpeechTranscriptionModel(endpoint: endpoint, model: model)
        case .voice: OpenAISpeechSynthesisModel(endpoint: endpoint, model: model)
        }
    }
}

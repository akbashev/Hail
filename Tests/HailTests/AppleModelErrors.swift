#if canImport(FoundationModels)
    import FoundationModels

    /// What Apple's own model says when a request is longer than its context, in Apple's own
    /// error, which AnyLanguageModel passes on as it is. Made here, apart from AnyLanguageModel's
    /// own `LanguageModelSession`.
    func applesContextExceeded() -> any Error {
        LanguageModelSession.GenerationError.exceededContextWindowSize(
            .init(debugDescription: "Content contains 8193 tokens, which exceeds the maximum allowed context size of 8192."))
    }
#endif

public import AnyLanguageModel
import HailCore

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// A response as its snapshots come, each as the snapshot says it: its text, the tools called so
/// far, and what it used. It answered only if the model wrote after its last tool call; text
/// written before a call isn't an answer.
struct ResponseSoFar<Output: Generable> {
    /// How a response that came to its end ended.
    enum Ending {
        case answered(Output)
        /// The answer ran out of room: the model wrote nothing after its last tool call, or what it
        /// wrote reached its token limit and is cut short.
        case ranOut
        /// The model wrote an answer that isn't the content asked for: `written` is what it wrote.
        case outOfShape(written: String)
    }

    private var text = ""
    private var calls = 0
    private var wroteAfterCalls: Int?
    /// The response is the last snapshot, once the stream ends: a snapshot that reads as complete
    /// JSON can still be partway, as FM's always do.
    private var last: (content: Output.PartiallyGenerated, raw: GeneratedContent)?
    /// The usage of the response's final request, as its snapshots report it: its input is how
    /// full the context is.
    private(set) var usage: LanguageModelSession.Usage?
    /// The most tokens the request lets its answer take, when it sets a limit.
    private let answerLimit: Int?
    /// How many tokens the model's window holds, the request and its answer together, when that's known.
    private let window: Int?

    init(answerLimit: Int? = nil, window: Int? = nil) {
        (self.answerLimit, self.window) = (answerLimit, window)
    }

    /// Whether the final request's answer took all the room it had: the tokens its request let it,
    /// or what was left of the model's window. It's cut short there. A model ends its answer at a
    /// limit and says nothing of it, as Foundation Models' does, so what the answer used says it. One
    /// that ends by itself on its last token reads as cut short too.
    var reachedTokenLimit: Bool {
        guard let usage else { return false }
        if let answerLimit, usage.output.totalTokenCount >= answerLimit { return true }
        if let window, usage.totalTokenCount >= window { return true }
        return false
    }

    /// Takes the next snapshot.
    mutating func receive(_ snapshot: LanguageModelSession.ResponseStream<Output>.Snapshot) {
        calls = snapshot.transcriptEntries.reduce(0) { count, entry in
            guard case .toolCalls(let calls) = entry else { return count }
            return count + calls.count
        }
        usage = snapshot.usage
        last = (snapshot.content, snapshot.rawContent)
        guard Output.self == String.self else {
            wroteAfterCalls = calls
            return
        }
        guard case .string(let snapshotText) = snapshot.rawContent.kind else { return }
        let delta = Self.delta(from: snapshotText, after: &text)
        if !delta.trimmed().isEmpty { wroteAfterCalls = calls }
    }

    /// How the response ended, once its stream did.
    func ending() throws -> Ending {
        guard !reachedTokenLimit, wroteAfterCalls == calls, let last else { return .ranOut }
        if let output = last.content as? Output { return .answered(output) }
        do {
            return .answered(try Output(last.raw))
        } catch {
            guard case .string(let text) = last.raw.kind else { return .outOfShape(written: last.raw.jsonString) }
            // JSON written as text, bare or in a Markdown fence, is that JSON: a model that writes its
            // answer instead of giving it still answers, its strings' lines broken as prose's are too.
            for json in [Self.fenced(text), text.trimmed()].compactMap({ $0 }) {
                if let output = try? Output(GeneratedContent(json: Self.escapingControlCharacters(json))) {
                    return .answered(output)
                }
            }
            // Plain text is all an object of one text property can say, so it says that.
            if let property = Output.generationSchema.soleTextProperty,
                let output = try? Output(GeneratedContent(properties: [property: text]))
            {
                return .answered(output)
            }
            return .outOfShape(written: text)
        }
    }

    /// What `text` holds when it's all one Markdown code block, ```` ```json ```` or a bare fence:
    /// the block's lines; `nil` for anything else.
    static func fenced(_ text: String) -> String? {
        let lines = text.trimmed().split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2, let first = lines.first, let last = lines.last, first.hasPrefix("```"),
            String(last).trimmed() == "```"
        else { return nil }
        return lines.dropFirst().dropLast().joined(separator: "\n")
    }

    /// `json` with the control characters written inside its strings escaped, as JSON writes them:
    /// a line break as `\n`. JSON that has none there is the same.
    static func escapingControlCharacters(_ json: String) -> String {
        var escaped = String.UnicodeScalarView()
        var inString = false
        var afterBackslash = false
        for scalar in json.unicodeScalars {
            guard inString else {
                if scalar == "\"" { inString = true }
                escaped.append(scalar)
                continue
            }
            if afterBackslash {
                afterBackslash = false
            } else if scalar == "\\" {
                afterBackslash = true
            } else if scalar == "\"" {
                inString = false
            } else if scalar.value < 0x20 {
                let written: String =
                    switch scalar {
                    case "\n": "\\n"
                    case "\r": "\\r"
                    case "\t": "\\t"
                    default:
                        "\\u" + String(repeating: "0", count: 4 - String(scalar.value, radix: 16).count)
                            + String(scalar.value, radix: 16)
                    }
                escaped.append(contentsOf: written.unicodeScalars)
                continue
            }
            escaped.append(scalar)
        }
        return String(escaped)
    }

    /// What a snapshot adds to the text before it: the suffix after `accumulated`.
    private static func delta(from snapshot: String, after accumulated: inout String) -> String {
        guard !snapshot.isEmpty else { return "" }
        if snapshot.hasPrefix(accumulated) {
            let start = snapshot.index(snapshot.startIndex, offsetBy: accumulated.count)
            let delta = String(snapshot[start...])
            accumulated = snapshot
            return delta
        }
        // A provider that replaces its partial snapshot is still represented faithfully: reset the
        // accumulator and publish the replacement.
        accumulated = snapshot
        return snapshot
    }
}

extension GenerationSchema {
    /// The name of an object's one property, when it's text the object must have, with no
    /// choices or pattern: the only thing such an object says, as plain text says it.
    var soleTextProperty: String? {
        guard let data = try? JSONEncoder().encode(self),
            case .object(var object)? = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        if case .string(let reference)? = object["$ref"], case .object(let definitions)? = object["$defs"] {
            guard case .object(let definition)? = definitions[String(reference.dropFirst("#/$defs/".count))]
            else { return nil }
            object = definition
        }
        guard object["type"] == .string("object"),
            case .object(let properties)? = object["properties"], properties.count == 1,
            let (name, value) = properties.first, case .object(let property) = value,
            property["type"] == .string("string"),
            property["enum"] == nil, property["pattern"] == nil, property["const"] == nil,
            case .array(let required)? = object["required"], required.contains(.string(name))
        else { return nil }
        return name
    }
}

import Crypto

#if canImport(FoundationEssentials)
    import FoundationEssentials
#else
    import Foundation
#endif

/// Per-element content digests before provider-specific request serialization.
///
/// Round N+1 of a tool loop should share its content prefix with round N.
/// Token counts cannot show where two requests diverge; comparing the
/// journaled chains can. The first differing index between two rounds is
/// the first element whose content changed. Provider transformations and
/// model tokenization are not represented by these diagnostics.
public enum RequestContentHash {
    /// One cumulative digest per element: the tool schemas first, then each
    /// message in request order.
    public static func chain(
        tools: [ToolDefinition],
        messages: [ModelEntry]
    ) -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var previous = Data()
        var digests: [String] = []

        func absorb(_ value: some Encodable) {
            var input = previous
            if let data = try? encoder.encode(value) {
                input.append(data)
            }
            let digest = Data(SHA256.hash(data: input))
            digests.append(digest.prefix(8).hexString)
            previous = digest
        }

        absorb(tools)
        for message in messages {
            absorb(message)
        }
        return digests
    }
}

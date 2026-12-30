import Foundation

extension AgentOutputFormat {
    static func validJSONKeys(_ keys: [String], for format: AgentOutputFormat) -> Bool {
        if keys.isEmpty { return true }
        guard format == .json, keys.count <= 16 else { return false }
        for key in keys {
            guard (1...64).contains(key.utf8.count) else { return false }
            for (offset, byte) in key.utf8.enumerated() {
                let letter = (65...90).contains(byte) || (97...122).contains(byte)
                guard letter || byte == 95 || (offset > 0 && (48...57).contains(byte)) else { return false }
            }
        }
        return Set(keys).count == keys.count
    }

    /// A generated document is untrusted text. It never grants access, executable
    /// instructions or evidence references, including when restored from a bundle.
    static func validateDocument(_ text: String, as format: AgentOutputFormat, jsonKeys: [String] = []) throws {
        _ = try checkedFieldText(text, as: format, jsonKeys: jsonKeys)
    }

    /// Buffer a field-constrained object until every key and value has passed
    /// validation. Only its decoded values may enter the provisional stream.
    static func checkedFieldText(_ text: String, as format: AgentOutputFormat, jsonKeys: [String]) throws -> String? {
        let invalid = ModelError(.invalidResponse)
        guard format != .evidence, validJSONKeys(jsonKeys, for: format),
              (1...131_072).contains(text.utf8.count),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isDisplayable(text) else { throw invalid }
        if format == .json {
            let object = try ProviderPrompt.checked(Data(text.utf8), maxBytes: 131_072)
            // Escaped keys and values must pass the same checks after decoding.
            // MCPFrame has already bounded nesting, key count and total size.
            guard isDisplayableValue(object) else { throw invalid }
            if !jsonKeys.isEmpty {
                // Swift dictionary lookup considers some non-ASCII spellings
                // canonically equivalent to ASCII. Check the returned names too.
                guard object.count == jsonKeys.count, validJSONKeys(Array(object.keys), for: .json)
                else { throw invalid }
                return try jsonKeys.map { key -> String in
                    guard let value = object[key] as? String else { throw invalid }
                    return value
                }.joined(separator: "\n")
            }
        }
        return nil
    }

    static func isDisplayable(_ text: String) -> Bool {
        guard !text.unicodeScalars.contains(where: {
            $0.properties.isBidiControl ||
            ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\r" && $0 != "\t")
        }) else { return false }
        let lower = text.lowercased()
        return !["lifeos:", "<think", "</think", "<analysis>", "</analysis>"].contains(where: lower.contains)
    }

    private static func isDisplayableValue(_ value: Any) -> Bool {
        if let text = value as? String { return isDisplayable(text) }
        if let items = value as? [Any] { return items.allSatisfy(isDisplayableValue) }
        if let object = value as? [String: Any] {
            return object.allSatisfy { isDisplayable($0.key) && isDisplayableValue($0.value) }
        }
        return true
    }
}

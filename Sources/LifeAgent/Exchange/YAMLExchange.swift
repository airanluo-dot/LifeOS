import Foundation

/// An intentionally small YAML 1.2 profile. Ordinary block mappings and
/// sequences, JSON scalars/flow collections, simple plain and single-quoted
/// text. No resolver for tags, aliases, merge directives or external files.
struct ExchangeYAML {
    private struct Line {
        let indent: Int
        let body: String
        var sequence: Bool { body == "-" || body.utf8.starts(with: [45, 32]) }
    }

    private var lines: ArraySlice<Line>
    private let budget: ExchangeBudget

    static func render(_ root: ExchangeValue) throws -> String {
        var result = "---\n"
        func emit(_ value: ExchangeValue, prefix: String, indent: String) throws {
            switch value {
            case let .object(values) where !values.isEmpty:
                try Task.checkCancellation()
                if !prefix.isEmpty { result += prefix + "\n" }
                for name in values.keys.sorted() {
                    guard let child = values[name] else { throw ExchangeError.malformed }
                    let key = ExchangeValue.simpleKey(name) && !ambiguous.contains(name.lowercased())
                        ? name : ExchangeValue.quote(name)
                    try emit(child, prefix: indent + key + ":", indent: indent + "  ")
                }
            case let .array(values) where !values.isEmpty:
                result += prefix + "\n"
                for child in values { try emit(child, prefix: indent + "-", indent: indent + "  ") }
            default:
                result += prefix + " " + (try value.json()) + "\n"
            }
            guard result.utf8.count <= ControlExchange.maximumFileBytes else { throw ExchangeError.quota }
        }
        try emit(root, prefix: "", indent: "")
        return result + "...\n"
    }

    static func parse(_ text: String, budget: ExchangeBudget) throws -> ExchangeValue {
        // Several common readers normalize raw NEL and Unicode paragraph
        // separators as line breaks. Require their JSON escape spellings.
        guard !text.unicodeScalars.contains(where: { scalar in
            switch scalar.value {
            case 0...9, 11...12, 14...31, 127...159, 0x2028, 0x2029, 0xfeff, 0xfffe, 0xffff: true
            default: false
            }
        }) else { throw ExchangeError.malformed }
        var lines: [Line] = []
        for raw in try ExchangeValue.lines(text) {
            // A combining mark at the start of a scalar can form a single
            // Swift Character with the preceding space. Syntax is ASCII.
            let body = raw.utf8.drop(while: { $0 == 32 })
            guard !body.isEmpty, body.first != 35 else { continue }
            let indent = raw.utf8.count - body.count
            guard indent <= 2 * ExchangeBudget.maximumDepth else { throw ExchangeError.quota }
            let line = Line(indent: indent, body: String(decoding: body, as: UTF8.self))
            // Normalize the common "- id: ..." spelling to a nested block.
            if line.body.utf8.starts(with: [45, 32]) {
                let rest = String(decoding: body.dropFirst(2), as: UTF8.self)
                if try pair(rest) != nil {
                    lines.append(Line(indent: indent, body: "-"))
                    lines.append(Line(indent: indent + 2, body: rest))
                    continue
                }
            }
            lines.append(line)
        }
        var input = lines[...]
        if input.first?.body == "---" { input = input.dropFirst() }
        if input.last?.body == "..." { input = input.dropLast() }
        guard input.first?.indent == 0 else { throw ExchangeError.malformed }
        if let first = input.first, first.body.hasPrefix("{") {
            return try budget.json(input.map(\.body).joined(separator: "\n"))
        }
        var parser = ExchangeYAML(lines: input, budget: budget)
        let result = try parser.block(depth: 0)
        guard parser.lines.isEmpty else { throw ExchangeError.malformed }
        return result
    }

    private mutating func block(depth: Int) throws -> ExchangeValue {
        try budget.take(depth)
        guard let head = lines.first else { throw ExchangeError.malformed }
        var array: [ExchangeValue] = []
        var object: [String: ExchangeValue] = [:]
        while let line = lines.first, line.indent == head.indent, line.sequence == head.sequence {
            lines = lines.dropFirst()
            let key: String
            let raw: String
            if line.sequence {
                key = ""
                raw = String(decoding: line.body.utf8.dropFirst(2), as: UTF8.self)
            } else {
                guard let pair = try Self.pair(line.body) else { throw ExchangeError.malformed }
                (key, raw) = pair
                guard key.utf8.count <= 512 else { throw ExchangeError.quota }
                guard object[key] == nil else { throw ExchangeError.duplicate }
            }
            let item: ExchangeValue
            if raw.isEmpty {
                guard let next = lines.first, next.indent > line.indent ||
                    (!line.sequence && next.sequence && next.indent == line.indent)
                else { throw ExchangeError.malformed }
                item = try block(depth: depth + 1)
            } else {
                item = try scalar(raw, depth: depth + 1)
            }
            if head.sequence { array.append(item) } else { object[key] = item }
        }
        return head.sequence ? .array(array) : .object(object)
    }

    private static let ambiguous: Set<String> = ["y", "n", "yes", "no", "on", "off", "true", "false", "null", "~"]

    private func scalar(_ raw: String, depth: Int) throws -> ExchangeValue {
        guard let first = raw.utf8.first else { throw ExchangeError.malformed }
        if first == 39 {
            try budget.take(depth)
            return try .string(Self.singleQuoted(raw))
        }
        if ["true", "false", "null"].contains(raw) || [34, 91, 123].contains(first) ||
            ((first == 45 || (48...57).contains(first)) && UUID(uuidString: raw) == nil) {
            return try budget.json(raw, depth: depth)
        }
        guard !Self.ambiguous.contains(raw.lowercased()), !raw.contains("#"), !raw.contains(": "),
              !raw.hasSuffix(":"), !raw.hasSuffix(" "),
              (65...90).contains(first) || (97...122).contains(first) || first == 95 || first >= 128 ||
                UUID(uuidString: raw) != nil else { throw ExchangeError.malformed }
        try budget.take(depth)
        return .string(raw)
    }

    /// A quoted key may itself contain colons or escaped quotes.
    private static func pair(_ body: String) throws -> (String, String)? {
        let bytes = Array(body.utf8)
        guard let first = bytes.first, first != 91 && first != 123 else { return nil }
        let index: Int
        let key: String
        if first == 34 || first == 39 {
            var i = 1
            while i < bytes.count {
                if first == 34 && bytes[i] == 92 { i += 2; continue }
                if bytes[i] == first {
                    if first == 39 && i + 1 < bytes.count && bytes[i + 1] == 39 { i += 2; continue }
                    break
                }
                i += 1
            }
            index = i + 1
            guard index < bytes.count, bytes[index] == 58 else { return nil }
            if first == 39 {
                key = try singleQuoted(String(decoding: bytes[..<index], as: UTF8.self))
            } else {
                guard let decoded = try? JSONDecoder().decode(String.self, from: Data(bytes[..<index]))
                else { throw ExchangeError.malformed }
                key = decoded
            }
        } else {
            guard let colon = bytes.firstIndex(of: 58) else { return nil }
            index = colon
            key = String(decoding: bytes[..<index], as: UTF8.self)
            guard ExchangeValue.simpleKey(key), !ambiguous.contains(key.lowercased()) else { return nil }
        }
        let rest = bytes[(index + 1)...]
        guard rest.isEmpty || rest.first == 32 else { return nil }
        return (key, String(decoding: rest.drop(while: { $0 == 32 }), as: UTF8.self))
    }

    private static func singleQuoted(_ raw: String) throws -> String {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 2, bytes.first == 39, bytes.last == 39 else { throw ExchangeError.malformed }
        var result = [UInt8](), i = 1
        while i < bytes.count - 1 {
            if bytes[i] == 39 {
                i += 1
                guard i < bytes.count - 1, bytes[i] == 39 else { throw ExchangeError.malformed }
            }
            result.append(bytes[i])
            i += 1
        }
        return String(decoding: result, as: UTF8.self)
    }
}

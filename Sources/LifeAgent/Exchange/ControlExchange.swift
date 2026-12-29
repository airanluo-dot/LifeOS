import Foundation

public enum ExchangeFormat: String, CaseIterable, Sendable {
    case json, yaml, markdown, csv, zip

    public init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "md": self = .markdown
        case "yml": self = .yaml
        case let value: self.init(rawValue: value)
        }
    }

    public var pathExtension: String { self == .markdown ? "md" : rawValue }
}

public enum ExchangeError: String, Error, LocalizedError, Sendable {
    case malformed, duplicate, unsupportedVersion, quota, sensitive, invalidArchive

    public var errorDescription: String? {
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        switch self {
        case .malformed: return zh ? "文件与所选交换格式不符。" : "The file does not match this exchange format."
        case .duplicate: return zh ? "文件包含重名字段。" : "Duplicate fields in this file."
        case .unsupportedVersion: return zh ? "不支持此交换包或条目的版本。" : "Unsupported package or item version."
        case .quota: return zh ? "文件或嵌套结构过大，请分批导出。" : "The document is too large or deeply nested."
        case .sensitive: return zh ? "请移除密钥和凭据字段。" : "Remove credentials and secret fields."
        case .invalidArchive: return zh ? "ZIP 结构或校验值有误。" : "Invalid ZIP structure or checksum."
        }
    }
}

/// Portable, inert data. Decoding does not install definitions, grant permissions,
/// trust historical receipts or make any network or filesystem calls.
public enum ControlExchange {
    public static let maximumFileBytes = 24 * 1_024 * 1_024
    static let maximumJSONBytes = 8 * 1_024 * 1_024
    static let maximumItems = 8_192
    static let groups = ["agents", "workflows", "tools", "runs", "artifacts"]

    public static func encode(_ json: Data, as format: ExchangeFormat) throws -> Data {
        let values = try parse(json, as: .json)
        let raw = try canonical(values)
        try Task.checkCancellation()
        let result: Data
        switch format {
        case .json: result = raw
        case .yaml: result = Data(try ExchangeYAML.render(.object(values)).utf8)
        case .markdown: result = Data(try ExchangeMarkdown.render(values).utf8)
        case .csv: result = Data(try ExchangeCSV.render(values).utf8)
        case .zip: result = try ExchangeZip.pack(raw)
        }
        guard result.count <= maximumFileBytes else { throw ExchangeError.quota }
        return result
    }

    /// The host must still validate domain semantics and show a preview before import.
    public static func decode(_ input: Data, as format: ExchangeFormat) throws -> Data {
        try canonical(parse(input, as: format))
    }

    private static func canonical(_ fields: [String: ExchangeValue]) throws -> Data {
        let text = try ExchangeValue.object(fields).json()
        guard text.utf8.count <= maximumJSONBytes else { throw ExchangeError.quota }
        return Data(text.utf8)
    }

    private static func parse(_ input: Data, as format: ExchangeFormat) throws -> [String: ExchangeValue] {
        try Task.checkCancellation()
        guard input.count <= maximumFileBytes else { throw ExchangeError.quota }
        let data = format == .zip ? try ExchangeZip.unpack(input) : input
        let body = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
        guard !body.contains(0), let text = String(validating: body, as: UTF8.self) else { throw ExchangeError.malformed }
        let budget = ExchangeBudget()
        let root: ExchangeValue
        switch format {
        case .json, .zip: root = try budget.json(text)
        case .markdown: root = try ExchangeMarkdown.parse(text, budget: budget)
        case .csv: root = try ExchangeCSV.parse(text, budget: budget)
        case .yaml: root = try ExchangeYAML.parse(text, budget: budget)
        }
        guard case let .object(fields) = root, fields["format"] == .string("org.lifeos.control"),
              fields["version"] == .literal("1") else { throw ExchangeError.unsupportedVersion }
        var count = 0
        for key in groups {
            guard case let .array(items) = fields[key] else { throw ExchangeError.malformed }
            count += items.count
            guard count <= maximumItems else { throw ExchangeError.quota }
            for item in items {
                guard case let .object(entry) = item, entry["version"] == .literal("1")
                else { throw ExchangeError.unsupportedVersion }
                if key == "runs", let snapshot = entry["toolBindings"] {
                    guard case let .array(bindings) = snapshot else { throw ExchangeError.malformed }
                    for binding in bindings {
                        guard case let .object(wrapper) = binding, wrapper["version"] == .literal("1") else {
                            throw ExchangeError.unsupportedVersion
                        }
                    }
                }
                if key == "artifacts", case let .object(record) = entry["record"],
                   let schema = record["schema"], schema != .literal("1") {
                    throw ExchangeError.unsupportedVersion
                }
            }
        }
        var remaining = ExchangeBudget.maximumValues
        try root.inspect(remaining: &remaining)
        return fields
    }
}

/// Keep numeric digits in text to avoid rounding identifiers or currency.
/// Normalize scientific notation for readers that expect a decimal point.
enum ExchangeValue: Equatable {
    case object([String: ExchangeValue]), array([ExchangeValue]), string(String), literal(String)

    private static let secrets: Set<String> = [
        "apikey", "apisecret", "accesstoken", "refreshtoken", "bearertoken", "credential", "credentials",
        "secret", "password", "passphrase", "authorization", "authorizationheader", "keychain", "keychainitem",
        "privatekey", "apitoken", "token", "clientsecret", "secretkey", "sessioncookie", "accesskey"
    ]

    /// Match the checker's NFKD + letter/number policy on Unicode scalars.
    /// Character-based filtering would keep invisible marks inside a letter.
    private static func fieldName(_ key: String) -> String {
        if key.utf8.allSatisfy({ $0 < 128 }) {
            return key.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let text = key.decomposedStringWithCompatibilityMapping.lowercased()
        return String(text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber: true
            default: false
            }
        })
    }

    func inspect(depth: Int = 0, remaining: inout Int) throws {
        guard depth <= ExchangeBudget.maximumDepth, remaining > 0 else { throw ExchangeError.quota }
        remaining -= 1
        switch self {
        case let .object(values):
            try Task.checkCancellation()
            for (key, value) in values {
                guard key.utf8.count <= 512 else { throw ExchangeError.quota }
                guard !key.utf8.contains(0) else { throw ExchangeError.malformed }
                guard !Self.secrets.contains(Self.fieldName(key)) else { throw ExchangeError.sensitive }
                try value.inspect(depth: depth + 1, remaining: &remaining)
            }
        case let .array(values):
            for value in values { try value.inspect(depth: depth + 1, remaining: &remaining) }
        case let .string(text):
            guard !text.utf8.contains(0) else { throw ExchangeError.malformed }
        case .literal: break
        }
    }

    // JSON double-quoted strings are also YAML 1.2 scalars. Escape non-ASCII
    // line breaks and controls that a YAML reader could otherwise normalize.
    static func quote(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 34: result += "\\\""
            case 92: result += "\\\\"
            case 9: result += "\\t"
            case 10: result += "\\n"
            case 13: result += "\\r"
            case 0...31, 127...159, 0x2028, 0x2029, 0xfeff, 0xfffe, 0xffff:
                result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }

    func json(pretty: Bool = false) throws -> String {
        var text = ""
        try append(to: &text, indent: pretty ? "\n" : "")
        return text
    }

    private func append(to text: inout String, indent: String) throws {
        let newline = indent.isEmpty ? "" : indent + "  "
        switch self {
        case let .string(value): text += Self.quote(value)
        case let .literal(token): text += token
        case let .object(values):
            try Task.checkCancellation()
            text += "{"
            for (index, key) in values.keys.sorted().enumerated() {
                if index > 0 { text += "," }
                text += newline + Self.quote(key) + (indent.isEmpty ? ":" : ": ")
                try values[key]?.append(to: &text, indent: newline)
            }
            if !values.isEmpty { text += indent }
            text += "}"
        case let .array(values):
            text += "["
            for (index, value) in values.enumerated() {
                if index > 0 { text += "," }
                text += newline
                try value.append(to: &text, indent: newline)
            }
            if !values.isEmpty { text += indent }
            text += "]"
        }
        guard text.utf8.count <= ControlExchange.maximumFileBytes else { throw ExchangeError.quota }
    }
}

final class ExchangeBudget {
    static let maximumDepth = 48
    static let maximumValues = 160_000
    private var remaining = maximumValues

    func take(_ depth: Int) throws {
        guard depth <= Self.maximumDepth, remaining > 0 else { throw ExchangeError.quota }
        remaining -= 1
        if remaining % 256 == 0 { try Task.checkCancellation() }
    }

    func json(_ text: String, depth: Int = 0) throws -> ExchangeValue {
        var parser = ExchangeJSON(bytes: Array(text.utf8), budget: self)
        let result = try parser.value(depth)
        parser.space()
        guard parser.byte == nil else { throw ExchangeError.malformed }
        return result
    }
}

/// Detect duplicate names before any decoder can choose which value wins.
/// Foundation handles Unicode escapes (including surrogate pairs) and numbers.
private struct ExchangeJSON {
    let bytes: [UInt8]
    let budget: ExchangeBudget
    var i = 0
    var byte: UInt8? { i < bytes.count ? bytes[i] : nil }

    mutating func space() {
        while let b = byte, b == 9 || b == 10 || b == 13 || b == 32 { i += 1 }
    }

    mutating func consume(_ expected: UInt8) -> Bool {
        space()
        if byte != expected { return false }
        i += 1
        return true
    }

    mutating func string() throws -> String {
        guard consume(34) else { throw ExchangeError.malformed }
        let start = i - 1
        while let b = byte, b != 34 { i += b == 92 ? 2 : 1 }
        guard byte == 34 else { throw ExchangeError.malformed }
        i += 1
        guard let result = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<i]))
        else { throw ExchangeError.malformed }
        return result
    }

    mutating func value(_ depth: Int) throws -> ExchangeValue {
        try budget.take(depth)
        if consume(123) {
            var fields: [String: ExchangeValue] = [:]
            if consume(125) { return .object(fields) }
            repeat {
                let key = try string()
                guard key.utf8.count <= 512 else { throw ExchangeError.quota }
                guard fields[key] == nil else { throw ExchangeError.duplicate }
                guard consume(58) else { throw ExchangeError.malformed }
                fields[key] = try value(depth + 1)
            } while consume(44)
            guard consume(125) else { throw ExchangeError.malformed }
            return .object(fields)
        }
        if consume(91) {
            var values = [ExchangeValue]()
            if consume(93) { return .array(values) }
            repeat { values.append(try value(depth + 1)) } while consume(44)
            guard consume(93) else { throw ExchangeError.malformed }
            return .array(values)
        }
        if byte == 34 { return try .string(string()) }
        let start = i
        while let b = byte, b > 32, b != 44, b != 125, b != 93 { i += 1 }
        guard (1...128).contains(i - start) else { throw ExchangeError.malformed }
        let token = String(decoding: bytes[start..<i], as: UTF8.self)
        if ["true", "false", "null"].contains(token) { return .literal(token) }
        guard let first = bytes[start..<i].first, first == 45 || (48...57).contains(first),
              let number = try? JSONDecoder().decode(Double.self, from: Data(bytes[start..<i])), number.isFinite
        else { throw ExchangeError.malformed }
        if let exponent = token.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            let base = token[..<exponent]
            if number == 0, base.utf8.contains(where: { (49...57).contains($0) }) {
                throw ExchangeError.malformed
            }
            let power = token[token.index(after: exponent)...]
            let sign = power.first == "-" || power.first == "+" ? "" : "+"
            let mantissa = String(base) + (base.contains(".") ? "" : ".0")
            let canonical = mantissa + "e" + sign + power
            guard canonical.utf8.count <= 128 else { throw ExchangeError.quota }
            return .literal(canonical)
        }
        return .literal(token)
    }
}

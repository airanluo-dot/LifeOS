import Foundation

extension ExchangeValue {
    static func simpleKey(_ value: String) -> Bool {
        func letter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) || b == 95 }
        guard let first = value.utf8.first, letter(first) else { return false }
        return value.utf8.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    static func lines(_ text: String) throws -> [Substring] {
        var count = 0
        for byte in text.utf8 where byte == 10 {
            count += 1
            guard count <= 2 * ExchangeBudget.maximumValues + 256 else { throw ExchangeError.quota }
        }
        let body = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !body.utf8.contains(13) else { throw ExchangeError.malformed }
        return body.split(separator: "\n", omittingEmptySubsequences: false)
    }
}

/// Only the named JSON fences are interpreted. User-supplied text is always
/// inside a JSON string and cannot close the fence or create a Markdown image.
enum ExchangeMarkdown {
    private static let heading = "# LifeOS Agent Control Center"

    static func render(_ root: [String: ExchangeValue]) throws -> String {
        let manifest = root.filter { !ControlExchange.groups.contains($0.key) }
        var result = heading + "\n"
        for key in ["manifest"] + ControlExchange.groups {
            let value: ExchangeValue = key == "manifest" ? .object(manifest) : root[key] ?? .array([])
            result += "\n## \(key)\n\n```json\n" + (try value.json(pretty: true)) + "\n```\n"
        }
        return result
    }

    static func parse(_ text: String, budget: ExchangeBudget) throws -> ExchangeValue {
        var lines = try ExchangeValue.lines(text)[...]
        func require(_ line: String) throws {
            while lines.first?.isEmpty == true { lines = lines.dropFirst() }
            guard lines.popFirst() == line[...] else { throw ExchangeError.malformed }
        }
        try require(heading)
        var result: [String: ExchangeValue] = [:]
        for key in ["manifest"] + ControlExchange.groups {
            try require("## \(key)")
            try require("```json")
            guard let end = lines.firstIndex(of: "```") else { throw ExchangeError.malformed }
            let content = try budget.json(lines[..<end].joined(separator: "\n"), depth: key == "manifest" ? 0 : 1)
            lines = lines[(end + 1)...]
            if key == "manifest" {
                guard case let .object(fields) = content, Set(fields.keys).isDisjoint(with: ControlExchange.groups)
                else { throw ExchangeError.malformed }
                result = fields
            } else { result[key] = content }
        }
        guard lines.allSatisfy(\.isEmpty) else { throw ExchangeError.malformed }
        return .object(result)
    }
}

/// RFC 4180 long form. A field is a JSON value, not an inferred spreadsheet type.
/// Negative numbers get an apostrophe. Every string retains its JSON quotes.
enum ExchangeCSV {
    private static let header = ["section", "index", "field", "value"]

    static func render(_ root: [String: ExchangeValue]) throws -> String {
        var result = header.joined(separator: ",") + "\r\n"
        func cell(_ string: String) -> String {
            var result = "\""
            for scalar in string.unicodeScalars {
                if scalar.value == 34 { result += "\"" }
                result.unicodeScalars.append(scalar)
            }
            result += "\""
            return result
        }
        func write(_ fields: [String: ExchangeValue], section: String, index: Int) throws {
            try Task.checkCancellation()
            for key in fields.keys.sorted() {
                guard let value = fields[key] else { throw ExchangeError.malformed }
                let name = ExchangeValue.simpleKey(key) ? key : ExchangeValue.quote(key)
                let raw = try value.json()
                let safe = raw.hasPrefix("-") ? "'" + raw : raw
                result += "\(section),\(index)," + cell(name) + "," + cell(safe) + "\r\n"
                guard result.utf8.count <= ControlExchange.maximumFileBytes else { throw ExchangeError.quota }
            }
        }
        try write(root.filter { !ControlExchange.groups.contains($0.key) }, section: "manifest", index: 0)
        for section in ControlExchange.groups {
            guard case let .array(items) = root[section] else { throw ExchangeError.malformed }
            for (index, item) in items.enumerated() {
                guard case let .object(fields) = item else { throw ExchangeError.malformed }
                try write(fields, section: section, index: index)
            }
        }
        return result
    }

    static func parse(_ text: String, budget: ExchangeBudget) throws -> ExchangeValue {
        var reader = Rows(bytes: Array(text.utf8))
        guard try reader.next() == header else { throw ExchangeError.malformed }
        var rows: [String: [Int: [String: ExchangeValue]]] = [:]
        while let cells = try reader.next() {
            let section = cells[0]
            guard section == "manifest" || ControlExchange.groups.contains(section),
                  cells[1].utf8.count <= 5, let index = Int(cells[1]), String(index) == cells[1],
                  (0..<ControlExchange.maximumItems).contains(index),
                  section != "manifest" || index == 0 else { throw ExchangeError.malformed }
            let name: String
            if ExchangeValue.simpleKey(cells[2]) { name = cells[2] }
            else if let key = try? JSONDecoder().decode(String.self, from: Data(cells[2].utf8)) { name = key }
            else { throw ExchangeError.malformed }
            guard name.utf8.count <= 512 else { throw ExchangeError.quota }
            guard section != "manifest" || !ControlExchange.groups.contains(name) else { throw ExchangeError.duplicate }
            let raw = cells[3].hasPrefix("'-") ? String(cells[3].dropFirst()) : cells[3]
            let value = try budget.json(raw, depth: section == "manifest" ? 1 : 3)
            guard rows[section, default: [:]][index, default: [:]].updateValue(value, forKey: name) == nil
            else { throw ExchangeError.duplicate }
        }
        guard var result = rows["manifest"]?[0] else { throw ExchangeError.malformed }
        for key in ControlExchange.groups {
            let entries = rows[key] ?? [:]
            result[key] = .array(try (0..<entries.count).map { index in
                guard let item = entries[index] else { throw ExchangeError.malformed }
                return .object(item)
            })
        }
        return .object(result)
    }

    private struct Rows {
        let bytes: [UInt8]
        var i = 0
        var current: UInt8? { i < bytes.count ? bytes[i] : nil }

        mutating func next() throws -> [String]? {
            guard current != nil else { return nil }
            var cells: [String] = []
            while true {
                guard cells.count < 4 else { throw ExchangeError.malformed }
                if current == 34 {
                    i += 1
                    var raw = [UInt8]()
                    while true {
                        guard let byte = current else { throw ExchangeError.malformed }
                        i += 1
                        if byte == 34 {
                            guard current == 34 else { break }
                            i += 1
                        }
                        raw.append(byte)
                    }
                    cells.append(String(decoding: raw, as: UTF8.self))
                } else {
                    let start = i
                    while let byte = current, byte != 10, byte != 13, byte != 44 {
                        guard byte != 34 else { throw ExchangeError.malformed }
                        i += 1
                    }
                    cells.append(String(decoding: bytes[start..<i], as: UTF8.self))
                }
                if current != 44 { break }
                i += 1
            }
            guard cells.count == 4 else { throw ExchangeError.malformed }
            if current == 13 { i += 1; guard current == 10 else { throw ExchangeError.malformed } }
            if current == 10 { i += 1 } else if current != nil { throw ExchangeError.malformed }
            return cells
        }
    }
}

import Foundation

/// Inert source annotations. The raw text is never rewritten, and every quote
/// must be an exact substring of the same revision shown by the native editor.
public enum OpenFormats {
    public struct Location: Codable, Sendable, Equatable {
        public let fragment: UUID
        public let container: String
        /// Nil for absent or ambiguous keys. Neither offsets nor row numbers are identities.
        public let key: String?
        public let field: String
    }

    public enum Output: String, Sendable { case plainText, structuredJSON }
    public enum Loss: String, Sendable, Codable {
        case identityHistoryAndAccess, relationshipsAndMetadata, attachments, annotations, title, structure
    }
    public struct Export: Sendable {
        public let data: Data
        public let losses: [Loss]
    }

    private enum Format: String, Codable {
        case markdown, csv, tsv, json, ics, vcf
        init?(ext: String) {
            switch ext.lowercased() {
            case "md": self = .markdown
            case "vcard": self = .vcf
            case let value: self.init(rawValue: value)
            }
        }
    }

    private struct Catalog: Codable {
        let version: Int
        let format: Format
        let checksum: String
        let locations: [Location]
    }

    private struct Address: Hashable {
        let container: Data
        let key: Data
        let field: Data

        init(container: String, key: String, field: String) {
            self.container = Data(container.utf8)
            self.key = Data(key.utf8)
            self.field = Data(field.utf8)
        }
    }

    /// Safe to call on all text imports. Avoid clobbering existing user data
    /// and never leave a partially annotated document on a parse failure.
    public static func annotate(_ input: Content, fileExtension: String) -> Content {
        guard let format = Format(ext: fileExtension), input.fragments.isEmpty, input.payload == nil,
              input.fields["extraction"] != "originalOnly", input.fields["open.status"] == nil,
              input.fields["open.format"] == nil else { return input }
        var output = input
        output.fields["open.format"] = format.rawValue
        do { return try index(output, format: format) }
        catch is CancellationError { output.fields["open.status"] = "cancelled" }
        catch LibraryError.tooLarge { output.fields["open.status"] = "quota" }
        catch { output.fields["open.status"] = "invalid" }
        return output
    }

    public static func locations(in content: Content) throws -> [Location] {
        try catalog(content).locations
    }

    /// Only explicit, unambiguous keys can carry identity across a reordered source.
    /// A pinned historical reference always remains at the old offset and version.
    public static func revising(_ previous: Content, text: String) throws -> Content {
        let old = try catalog(previous)
        guard previous.fragments.map(\.id) == old.locations.map(\.fragment) else {
            throw LibraryError.conflict // user-added marks need a separate reconciliation
        }
        if previous.text.utf8.elementsEqual(text.utf8) { return previous }
        // Verify imported metadata against the old source before reusing identity.
        let expected = try index(Content(title: previous.title, text: previous.text), format: old.format)
        guard try regions(previous) == regions(expected) else { throw LibraryError.invalidAnchor }
        var matches: [Address: Fragment] = [:]
        for (part, location) in zip(previous.fragments, old.locations) {
            if let key = location.key {
                let address = Address(container: location.container, key: key, field: location.field)
                guard matches.updateValue(part, forKey: address) == nil else { throw LibraryError.ambiguous }
            }
        }
        var next = previous
        next.text = text
        return try index(next, format: old.format, prior: matches)
    }

    private static func catalog(_ content: Content) throws -> Catalog {
        guard let data = content.payload, data.count <= 2_097_152,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              catalog.version == 1, catalog.format.rawValue == content.fields["open.format"],
              catalog.checksum == digest(Data(content.text.utf8)),
              catalog.locations.count <= 2048,
              Set(catalog.locations.map(\.fragment)).count == catalog.locations.count,
              Set(catalog.locations.map(\.fragment)).isSubset(of: Set(content.fragments.map(\.id)))
        else { throw LibraryError.invalidAnchor }
        return catalog
    }

    private static func index(
        _ input: Content, format: Format, prior: [Address: Fragment] = [:]
    ) throws -> Content {
        try Task.checkCancellation()
        let source = try Source(input.text)
        let groups: [Group]
        switch format {
        case .markdown: groups = try source.markdown()
        case .csv, .tsv: groups = try source.table(separator: format == .csv ? 44 : 9)
        case .json:
            var parser = JSONSource(source)
            groups = try parser.parse()
        case .ics, .vcf: groups = try source.components(calendar: format == .ics)
        }

        var records = Set<String>(), repeated = Set<String>()
        for group in groups {
            if let key = group.key, !records.insert(group.container + "\0" + key).inserted {
                repeated.insert(group.container + "\0" + key)
            }
        }
        var result: [(Int, Fragment, Location)] = []
        let body = input.text
        for group in groups {
            try Task.checkCancellation()
            let counts = Dictionary(grouping: group.parts, by: \.field)
            let bounds = try source.indices(group.bounds)
            for part in group.parts where !part.range.isEmpty {
                guard result.count < 2048, part.range.count <= 65_536 else { throw LibraryError.tooLarge }
                let key = group.key.flatMap {
                    repeated.contains(group.container + "\0" + $0) || counts[part.field]?.count != 1 ? nil : $0
                }
                let previous = key.flatMap { prior[Address(container: group.container, key: $0, field: part.field)] }
                let block: UUID
                if case let .text(id, _, _, _, _) = previous?.anchor { block = id }
                else { block = UUID() }
                let range = try source.indices(part.range)
                let prefix = body[bounds.lowerBound..<range.lowerBound].suffix(16)
                let suffix = body[range.upperBound..<bounds.upperBound].prefix(16)
                let ns = NSRange(range, in: body)
                let anchor = Anchor.text(block: block, utf16: ns.location, length: ns.length,
                                         prefix: prefix.utf8.count <= 96 ? String(prefix) : "",
                                         suffix: suffix.utf8.count <= 96 ? String(suffix) : "")
                let partID = previous?.id ?? UUID()
                let fragment = Fragment(id: partID, quote: String(body[range]), anchor: anchor)
                let location = Location(fragment: partID, container: group.container, key: key, field: part.field)
                result.append((ns.location, fragment, location))
            }
        }
        result.sort { $0.0 < $1.0 }
        var output = input
        output.fragments = result.map(\.1)
        let data = try encode(Catalog(version: 1, format: format, checksum: digest(Data(source.bytes)),
                                      locations: result.map(\.2)))
        guard data.count <= 2_097_152 else { throw LibraryError.tooLarge }
        output.payload = data
        output.fields["open.format"] = format.rawValue
        output.fields["open.status"] = result.isEmpty ? "empty" : "indexed"
        return output
    }
}

// MARK: - Explicit, lossy file transfer

extension OpenFormats {
    private struct Region: Codable, Equatable {
        let container: String
        let key: String?
        let field: String
        let startUTF16: Int
        let lengthUTF16: Int
    }

    private static func regions(_ content: Content) throws -> [Region] {
        let locations = try catalog(content).locations
        return try zip(locations, content.fragments).map { location, part in
            guard part.id == location.fragment, case let .text(_, start, length, _, _) = part.anchor
            else { throw LibraryError.invalidAnchor }
            return Region(container: location.container, key: location.key, field: location.field,
                          startUTF16: start, lengthUTF16: length)
        }
    }

    private struct Document: Codable {
        let format: String
        let version: Int
        let title: String
        let text: String
        let source: Format?
        let regions: [Region]
    }

    /// A small, public document format. It contains no command, grant, object
    /// ID, local path metadata, or inherited library state. Use an archive for history.
    public static func export(_ content: Content, as output: Output) throws -> Export {
        try Task.checkCancellation()
        guard content.text.utf8.count <= 4_194_304 else { throw LibraryError.tooLarge }
        guard !content.text.utf8.contains(0) else { throw LibraryError.malformed }
        var losses: [Loss] = [.identityHistoryAndAccess, .relationshipsAndMetadata, .attachments, .annotations]
        switch output {
        case .plainText:
            losses += [.title, .structure]
            return Export(data: Data(content.text.utf8), losses: losses)
        case .structuredJSON:
            let source = (try? catalog(content))?.format
            guard !content.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !content.title.utf8.contains(0) else { throw LibraryError.malformed }
            var entries: [Region] = []
            if let source {
                // Regenerate only from the selected visible text. Never copy
                // arbitrary extension metadata into a general file export.
                let visible = Content(title: content.title, text: content.text)
                entries = try regions(index(visible, format: source))
            } else { losses.append(.structure) }
            let document = Document(format: "org.lifeos.text", version: 1, title: content.title,
                                    text: content.text, source: source, regions: entries)
            let bytes = try encode(document)
            guard bytes.count <= 8_388_608 else { throw LibraryError.tooLarge }
            return Export(data: bytes, losses: losses)
        }
    }

    /// Creates a new draft. If committing, pass these exact bytes in originals.
    /// The only allowed semantics are a title, literal text and a known source format.
    public static func read(_ data: Data, as input: Output, title: String = "Text") throws -> Content {
        try Task.checkCancellation()
        var content: Content
        switch input {
        case .plainText:
            guard data.count <= 4_194_304 else { throw LibraryError.tooLarge }
            guard let text = String(validating: data, as: UTF8.self) else { throw LibraryError.malformed }
            content = Content(title: title, text: text)
        case .structuredJSON:
            guard data.count <= 8_388_608 else { throw LibraryError.tooLarge }
            guard let document = try? JSONDecoder().decode(Document.self, from: data),
                  document.format == "org.lifeos.text", document.version == 1
            else { throw LibraryError.unsupportedSchema }
            content = Content(title: document.title, text: document.text)
            if let source = document.source {
                content = try index(content, format: source)
                guard try regions(content) == document.regions else { throw LibraryError.invalidAnchor }
            } else if !document.regions.isEmpty { throw LibraryError.invalidAnchor }
        }
        guard content.text.utf8.count <= 4_194_304 else { throw LibraryError.tooLarge }
        guard !content.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !content.title.utf8.contains(0), !content.text.utf8.contains(0) else { throw LibraryError.malformed }
        content.original = digest(data)
        return content
    }
}

// MARK: - Bounded UTF-8 source coordinates

private struct Part {
    let field: String
    let range: Range<Int>
}

private struct Group {
    let container: String
    let key: String?
    let bounds: Range<Int>
    let parts: [Part]
}

private struct Source {
    let text: String
    let bytes: [UInt8]
    let start: Int

    init(_ text: String) throws {
        guard text.utf8.count <= 1_048_576 else { throw LibraryError.tooLarge }
        guard !text.utf8.contains(0) else { throw LibraryError.malformed }
        self.text = text
        bytes = Array(text.utf8)
        start = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
    }

    func value(_ bounds: Range<Int>) -> String { String(decoding: bytes[bounds], as: UTF8.self) }

    func indices(_ bounds: Range<Int>) throws -> Range<String.Index> {
        func index(_ offset: Int) throws -> String.Index {
            let position = text.utf8.index(text.utf8.startIndex, offsetBy: offset)
            guard let result = position.samePosition(in: text) else { throw LibraryError.invalidAnchor }
            return result
        }
        return try index(bounds.lowerBound)..<index(bounds.upperBound)
    }

    func lines(fold: Bool = false) throws -> [Range<Int>] {
        var result: [Range<Int>] = []
        var i = start
        while i < bytes.count {
            try Task.checkCancellation()
            let begin = i
            while i < bytes.count && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
            if fold && (bytes[begin] == 32 || bytes[begin] == 9) {
                guard let prior = result.popLast(), !prior.isEmpty else { throw LibraryError.malformed }
                result.append(prior.lowerBound..<i)
            } else { result.append(begin..<i) }
            guard result.count <= 8192 else { throw LibraryError.tooLarge }
            if i < bytes.count, bytes[i] == 13 { i += 1 }
            if i < bytes.count, bytes[i] == 10 { i += 1 }
        }
        return result
    }

    func markdown() throws -> [Group] {
        var result: [Group] = []
        var fence: (byte: UInt8, count: Int, start: Int)?
        func emit(_ field: String, _ range: Range<Int>) {
            result.append(Group(container: "markdown", key: nil, bounds: range,
                                parts: [Part(field: field, range: range)]))
        }
        for line in try lines() {
            let visible = bytes[line].drop(while: { $0 == 32 || $0 == 9 })
            guard let first = visible.first else { continue }
            let run = visible.prefix(while: { $0 == first })
            if let open = fence {
                if first == open.byte, run.count >= open.count,
                   visible.dropFirst(run.count).allSatisfy({ $0 == 32 || $0 == 9 }) {
                    emit("code", open.start..<line.upperBound)
                    fence = nil
                }
            } else if (first == 96 || first == 126) && run.count >= 3 {
                fence = (first, run.count, line.lowerBound)
            } else {
                let heading = first == 35 && run.count <= 6
                let list = [42, 43, 45].contains(first) && run.count == 1
                let separated = [9, 32].contains(visible.dropFirst(run.count).first ?? 0)
                emit(separated && heading ? "heading" : separated && list ? "list" : "line", line)
            }
        }
        if let open = fence { emit("code", open.start..<bytes.count) }
        return result
    }
}

// MARK: - Delimited tables

private extension Source {
    func table(separator: UInt8) throws -> [Group] {
        var i = start, total = 0
        var columns: [String] = [], keyColumn: Int?
        var result: [Group] = []
        func logicalValue(_ span: Range<Int>) -> String {
            value(span).replacingOccurrences(of: "\"\"", with: "\"")
        }
        while i < bytes.count {
            try Task.checkCancellation()
            let begin = i
            var cells: [Range<Int>] = []
            while true {
                total += 1
                guard total <= 8192 && cells.count < 256 else { throw LibraryError.tooLarge }
                if i < bytes.count, bytes[i] == 34 {
                    i += 1
                    let from = i
                    while true {
                        guard i < bytes.count else { throw LibraryError.malformed }
                        if bytes[i] == 34 {
                            if i + 1 < bytes.count, bytes[i + 1] == 34 { i += 2; continue }
                            cells.append(from..<i)
                            i += 1
                            break
                        }
                        i += 1
                    }
                } else {
                    let from = i
                    while i < bytes.count && ![separator, 10, 13].contains(bytes[i]) {
                        guard bytes[i] != 34 else { throw LibraryError.malformed }
                        i += 1
                    }
                    cells.append(from..<i)
                }
                guard i < bytes.count, bytes[i] == separator else { break }
                i += 1
            }
            let row = begin..<i
            guard i == bytes.count || bytes[i] == 13 || bytes[i] == 10 else { throw LibraryError.malformed }
            if i < bytes.count, bytes[i] == 13 { i += 1 }
            if i < bytes.count, bytes[i] == 10 { i += 1 }
            guard !row.isEmpty else { continue }
            if columns.isEmpty {
                let labels = cells.map(logicalValue)
                let candidates = labels.indices.filter { ["id", "uid", "uuid"].contains(labels[$0].lowercased()) }
                if candidates.count == 1, Set(labels).count == labels.count,
                   labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) {
                    columns = labels
                    keyColumn = candidates.first
                    continue
                }
                // Without a verifiable key, retain the first row as data too.
                columns = Array(repeating: "cell", count: labels.count)
            }
            guard cells.count == columns.count else { throw LibraryError.malformed }
            let key = keyColumn.flatMap { offset -> String? in
                let value = logicalValue(cells[offset])
                guard !value.isEmpty, value.utf8.count <= 256 else { return nil }
                return columns[offset] + "=" + value
            }
            result.append(Group(container: separator == 44 ? "csv" : "tsv", key: key, bounds: row,
                                parts: cells.indices.map { Part(field: columns[$0], range: cells[$0]) }))
        }
        return result
    }
}

// MARK: - iCalendar and vCard property boundaries

private extension Source {
    struct Component {
        let name: String
        let begin: Int
        var parts: [Part] = []
        var uid: String?
        var recurrence: String?

        func record(through end: Int) -> Group {
            let key = uid.flatMap { uid -> String? in
                guard !uid.isEmpty, uid.utf8.count + (recurrence?.utf8.count ?? 0) <= 256 else { return nil }
                return "\(uid.utf8.count):" + uid + (recurrence ?? "")
            }
            return Group(container: name, key: key, bounds: begin..<end, parts: parts)
        }
    }

    func components(calendar: Bool) throws -> [Group] {
        let calendarFields: Set<String> = [
            "UID", "RECURRENCE-ID", "SUMMARY", "DTSTART", "DTEND", "DUE", "LOCATION", "DESCRIPTION",
            "STATUS", "DURATION", "RRULE", "ORGANIZER", "ATTENDEE", "URL", "CATEGORIES"
        ]
        let contactFields: Set<String> = [
            "UID", "FN", "N", "NICKNAME", "ORG", "TITLE", "ROLE", "EMAIL", "TEL", "ADR",
            "NOTE", "BDAY", "REV", "URL"
        ]
        var result: [Group] = [], stack: [Component] = []
        var foundRoot = false
        for line in try lines(fold: true) where !line.isEmpty {
            try Task.checkCancellation()
            var quoted = false
            let colon = bytes[line].firstIndex { byte in
                if byte == 34 { quoted.toggle() }
                return !quoted && byte == 58
            }
            guard let colon, colon - line.lowerBound <= 512 else { throw LibraryError.malformed }
            let descriptor = value(line.lowerBound..<colon)
            guard let name = descriptor.split(separator: ";", omittingEmptySubsequences: false)
                .first?.split(separator: ".").last?.uppercased(),
                name.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 })
            else { throw LibraryError.malformed }
            let range = (colon + 1)..<line.upperBound
            if name == "BEGIN" || name == "END" {
                guard descriptor.uppercased() == name, (1...64).contains(range.count) else {
                    throw LibraryError.malformed
                }
                let type = value(range).uppercased()
                if name == "BEGIN" {
                    guard stack.count < 8 else { throw LibraryError.tooLarge }
                    if stack.isEmpty {
                        guard type == (calendar ? "VCALENDAR" : "VCARD") else { throw LibraryError.malformed }
                        foundRoot = true
                    } else if !calendar || type == "VCALENDAR" { throw LibraryError.malformed }
                    stack.append(Component(name: type, begin: line.lowerBound))
                } else {
                    guard let item = stack.popLast(), item.name == type else { throw LibraryError.malformed }
                    if !item.parts.isEmpty { result.append(item.record(through: line.upperBound)) }
                }
                continue
            }
            guard let current = stack.last else { throw LibraryError.malformed }
            if calendar {
                guard stack.count == 2, ["VEVENT", "VTODO", "VJOURNAL"].contains(current.name),
                      calendarFields.contains(name) else { continue }
            } else if !contactFields.contains(name) { continue }
            if name == "UID" {
                guard current.uid == nil else { throw LibraryError.malformed }
                stack[stack.count - 1].uid = value(range)
            } else if name == "RECURRENCE-ID" {
                guard current.recurrence == nil else { throw LibraryError.malformed }
                stack[stack.count - 1].recurrence = descriptor + ":" + value(range)
            }
            // Keep parameters significant. A timezone or mail type change
            // cannot inherit a citation as though the property were identical.
            stack[stack.count - 1].parts.append(Part(field: descriptor, range: range))
        }
        guard foundRoot, stack.isEmpty else { throw LibraryError.malformed }
        return result
    }
}

// MARK: - JSON scalar source ranges

/// Foundation decodes strings and validates numbers. A bounded structural
/// walk retains duplicate values, source order, spelling and UTF-8 ranges.
private struct JSONSource {
    private let source: Source
    private var i: Int
    private var tokens = 0
    private var groups: [Group] = []
    private var byte: UInt8? { i < source.bytes.count ? source.bytes[i] : nil }

    private struct Scalar {
        let range: Range<Int>
        let stable: String?
    }

    init(_ source: Source) {
        self.source = source
        i = source.start
    }

    mutating func parse() throws -> [Group] {
        if let scalar = try value(depth: 0, path: "$") {
            groups.append(Group(container: "json", key: nil, bounds: scalar.range,
                                parts: [Part(field: "value", range: scalar.range)]))
        }
        space()
        guard byte == nil else { throw LibraryError.malformed }
        return groups
    }

    private mutating func space() {
        while let b = byte, [9, 10, 13, 32].contains(b) { i += 1 }
    }

    private mutating func consume(_ b: UInt8) -> Bool {
        space()
        guard byte == b else { return false }
        i += 1
        return true
    }

    private mutating func string() throws -> (Range<Int>, String) {
        guard consume(34) else { throw LibraryError.malformed }
        let start = i
        while let b = byte, b != 34 { i += b == 92 ? 2 : 1 }
        guard byte == 34 else { throw LibraryError.malformed }
        let range = start..<i
        i += 1
        let token = Data(source.bytes[(start - 1)..<i])
        guard let decoded = try? JSONDecoder().decode(String.self, from: token) else {
            throw LibraryError.malformed
        }
        return (range, decoded)
    }

    private mutating func value(depth: Int, path: String) throws -> Scalar? {
        try Task.checkCancellation()
        tokens += 1
        guard depth <= 32, tokens <= 8192, path.utf8.count <= 512 else { throw LibraryError.tooLarge }
        space()
        let begin = i
        if byte == 123 || byte == 91 {
            guard depth < 32 else { throw LibraryError.tooLarge }
            let object = byte == 123
            let end: UInt8 = object ? 125 : 93
            i += 1
            if consume(end) { return nil }
            var parts: [Part] = [], keys = Set<String>(), ids: [String] = []
            repeat {
                var field = "value"
                if object {
                    field = try string().1
                    guard field.utf8.count <= 256 else { throw LibraryError.tooLarge }
                    guard keys.insert(field).inserted, consume(58) else { throw LibraryError.malformed }
                }
                let escaped = field.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                let child = object ? path + "/key:" + escaped : path + "/[]"
                if let scalar = try value(depth: depth + 1, path: child) {
                    parts.append(Part(field: field, range: scalar.range))
                    if ["id", "uid", "uuid"].contains(field.lowercased()),
                       let key = scalar.stable, key.utf8.count <= 256 { ids.append(field + "=" + key) }
                }
            } while consume(44)
            guard consume(end) else { throw LibraryError.malformed }
            if !parts.isEmpty {
                groups.append(Group(container: "json:" + path, key: ids.count == 1 ? ids.first : nil,
                                    bounds: begin..<i, parts: parts))
            }
            return nil
        }
        if byte == 34 {
            let (range, decoded) = try string()
            return Scalar(range: range, stable: decoded.isEmpty ? nil : "s:" + decoded)
        }
        while let b = byte, ![9, 10, 13, 32, 44, 93, 125].contains(b) { i += 1 }
        let range = begin..<i
        guard (1...128).contains(range.count) else { throw LibraryError.malformed }
        let literal = source.value(range)
        if ["null", "true", "false"].contains(literal) { return Scalar(range: range, stable: nil) }
        guard let number = try? JSONDecoder().decode(Double.self, from: Data(source.bytes[range])),
              number.isFinite else { throw LibraryError.malformed }
        return Scalar(range: range, stable: Int64(literal) == nil ? nil : "n:" + literal)
    }
}

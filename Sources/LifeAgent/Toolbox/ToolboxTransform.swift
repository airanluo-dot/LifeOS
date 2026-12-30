import Foundation

/// Pure, bounded transformations of a single checked excerpt. No dynamic
/// dispatch into modules, no regular expressions supplied by the caller.
enum ToolboxTransform: Sendable, Equatable {
    case lines([String], truncated: Bool)
    case count(Int)

    static func run(_ tool: ToolDefinition, on text: String, query: String?) throws -> Self {
        let options: String.CompareOptions = tool.caseSensitive == false ? [.caseInsensitive, .literal] : [.literal]
        switch tool.action {
        case .countOccurrences:
            guard let query, !query.isEmpty else { throw ToolboxError.invalidArguments }
            var start = text.startIndex
            var total = 0
            while start < text.endIndex, let found = text.range(of: query, options: options, range: start..<text.endIndex) {
                try Task.checkCancellation()
                guard found.upperBound > start else { throw ToolboxError.invalidArguments }
                total += 1
                start = found.upperBound
            }
            return .count(total)
        case .matchingLines, .headings:
            guard let maxResults = tool.maxResults else { throw ToolboxError.malformedManifest }
            var matches = [String]()
            for line in text.split(whereSeparator: \.isNewline) {
                try Task.checkCancellation()
                if tool.action == .headings {
                    let column = line.drop(while: { $0 == " " })
                    let hashes = column.prefix(while: { $0 == "#" })
                    let tail = column.dropFirst(hashes.count)
                    guard line.count - column.count <= 3, (1...6).contains(hashes.count),
                          tail.isEmpty || tail.first == " " || tail.first == "\t" else { continue }
                } else {
                    guard let query, !query.isEmpty else { throw ToolboxError.invalidArguments }
                    guard line.range(of: query, options: options) != nil else { continue }
                }
                if matches.count == maxResults { return .lines(matches, truncated: true) }
                matches.append(String(line))
            }
            return .lines(matches, truncated: false)
        default:
            throw ToolboxError.malformedManifest
        }
    }
}

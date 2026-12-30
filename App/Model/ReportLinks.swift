import Foundation
import LifeCore

/// Convert only citations into tappable ranges. Never parse model text as Markdown, HTML, or a URL.
enum ReportLinks {
    static func body(_ record: Record) -> AttributedString {
        let text = record.content.text
        guard ["review", "artifact"].contains(record.kind), ["agent.local", "agent.control"].contains(record.author),
              !record.content.links.isEmpty, text.utf8.count <= 512 * 1_024,
              let expression = try? NSRegularExpression(pattern: #"\[([1-9][0-9]{0,4})\]"#)
        else { return AttributedString(text) }
        var result = AttributedString()
        var previous = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let token = Range(match.range(at: 0), in: text),
                  let number = Range(match.range(at: 1), in: text),
                  let index = Int(text[number]), record.content.links.indices.contains(index - 1) else { continue }
            result.append(AttributedString(String(text[previous..<token.lowerBound])))
            var link = AttributedString(String(text[token]))
            link.link = record.content.links[index - 1].url
            result.append(link)
            previous = token.upperBound
        }
        result.append(AttributedString(String(text[previous...])))
        return result
    }
}

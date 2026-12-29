import Foundation
import LifeCore

/// The portable artifact payload maps each selectable finding to the one-based source order.
/// Numbers are display positions, not identities. The referenced versions live in Content.links.
public struct FindingIndex: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public enum Origin: String, Codable, Sendable { case model, comparison }
        public let fragment: UUID
        public let origin: Origin
        public let citations: [Int]
    }

    public let version: Int
    public let entries: [Entry]

    /// Resolve a finding inside an already authorized artifact. Following each resulting
    /// reference still requires a new access check; the returned URLs carry no authority.
    public static func sources(for ref: Reference, in artifact: Record) throws -> [Reference] {
        guard let id = ref.fragment, artifact.ref(id) == ref,
              let item = try validated(artifact).entries.first(where: { $0.fragment == id }) else {
            throw ReviewError.invalidScope
        }
        return item.citations.map { artifact.content.links[$0 - 1] }
    }

    /// Narrow a direct source change to only those findings whose pinned citations depend on it.
    /// No automatic factual verdict. Pure reordering cannot invalidate a fragment.
    public static func affected(in artifact: Record, by diff: RevisionDifference) throws -> [Reference] {
        let index = try validated(artifact)
        let changed = Set(diff.changed + diff.removed)
        let all = diff.originalChanged || !Set(diff.fieldsChanged).isDisjoint(with: ["deleted", "memory"])
        return index.entries.compactMap { entry in
            let affected = entry.citations.contains { number in
                let source = artifact.content.links[number - 1]
                guard source.library == diff.before.library, source.object == diff.before.object else { return false }
                guard let fragment = source.fragment else { return true }
                return all || changed.contains(fragment)
            }
            return affected ? artifact.ref(entry.fragment) : nil
        }
    }

    private static func validated(_ artifact: Record) throws -> Self {
        guard artifact.kind == "artifact", let data = artifact.content.payload else {
            throw ReviewError.invalidScope
        }
        let index = try JSONDecoder().decode(Self.self, from: data)
        guard index.version == 1,
              index.entries.map(\.fragment) == artifact.content.fragments.map(\.id),
              index.entries.allSatisfy({ entry in
                  !entry.citations.isEmpty && Set(entry.citations).count == entry.citations.count &&
                      entry.citations.allSatisfy({ $0 > 0 && $0 <= artifact.content.links.count })
              }) else { throw ReviewError.invalidResponse }
        return index
    }
}

/// A conservative, reproducible comparison of explicit wording. It is always labelled
/// separately from provider output. It never upgrades an unverified claim to a fact.
struct SourceReview {
    let inputs: [ReviewInput]
    let observations: [ModelFinding]

    private var chinese: Bool {
        inputs.contains { $0.text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) } }
            || Locale.preferredLanguages.first?.hasPrefix("zh") == true
    }

    var title: String { chinese ? "证据复核草稿" : "Evidence review draft" }

    func render(remote: Bool = false) -> (text: String, fragments: [Fragment], index: FindingIndex) {
        var text = ""
        var fragments = [Fragment]()
        var entries = [FindingIndex.Entry]()
        func add(_ finding: ModelFinding, origin: FindingIndex.Entry.Origin) {
            let markers = finding.citations.map { "[\($0)]" }.joined(separator: " ")
            let suffix = " " + markers
            let anchor = Anchor.text(block: UUID(), utf16: text.utf16.count, length: finding.statement.utf16.count,
                                      prefix: "\n", suffix: suffix)
            let fragment = Fragment(quote: finding.statement, anchor: anchor)
            fragments.append(fragment)
            entries.append(FindingIndex.Entry(fragment: fragment.id, origin: origin, citations: finding.citations))
            text += finding.statement + suffix + "\n"
        }
        if !observations.isEmpty {
            if remote {
                text += chinese ? "远程模型判断（待核对）\n" : "Remote model findings (unverified)\n"
            } else {
                text += chinese ? "本地模型判断（待核对）\n" : "Local model findings (unverified)\n"
            }
            for row in observations { add(row, origin: .model) }
            text += "\n"
        }
        text += chinese ? "原文核对\n" : "Source comparison\n"
        for row in comparisons() { add(row, origin: .comparison) }
        text += chinese ? "\n所引摘录\n" : "\nSources\n"
        for input in inputs {
            let preview = input.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .replacingOccurrences(of: "[", with: "［")
                .replacingOccurrences(of: "]", with: "］")
            let clipped = preview.count > 180 ? String(preview.prefix(180)) + "…" : preview
            text += "[\(input.index)] " + clipped + "\n"
        }
        text += chinese
            ? "\n只核对获批文本。未检查其他材料、原音或外部事实。重复引文不增加独立证据。"
            : "\nOnly approved text was compared. Other material, original media and external facts remain unchecked. Repeated quotes are not independent evidence."
        return (text, fragments, FindingIndex(version: 1, entries: entries))
    }

    private func comparisons() -> [ModelFinding] {
        let claims = inputs.filter(\.isClaim)
        let sources = inputs.filter(\.isSource)
        let trialTerms = ["试行", "试用", "先试", "尝试", "暂时", "暂定", "trial", "try for", "temporary", "pilot"]
        let durationTerms = ["长期", "永久", "一直", "长久", "long-term", "long term", "permanent", "indefinite"]
        let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日", "周天",
                        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        let cautionTerms = ["不", "未", "取消", "改为", "改成", "改到", "否", "?", "？",
                            "not ", "never", "cancel", "instead", "changed", "except", "no "]
        func matches(_ item: ReviewInput, _ terms: [String]) -> Bool {
            let normalized = item.text.lowercased().replacingOccurrences(of: "星期", with: "周")
            return terms.contains { normalized.contains($0) }
        }
        let cautions = sources.filter { matches($0, cautionTerms) }
        let trials = sources.filter { matches($0, trialTerms) && !matches($0, cautionTerms) }
        let durations = sources.filter { matches($0, durationTerms) }
        var results: [ModelFinding] = []
        func add(_ zh: String, _ en: String, _ cited: [ReviewInput]) {
            results.append(ModelFinding(statement: chinese ? zh : en, citations: cited.map(\.index)))
        }
        if !cautions.isEmpty {
            add("原文含变更、疑问或否定措辞，请核查是否有反证。",
                "Check possible changes, questions or negations for counterevidence.", cautions)
        }
        if !trials.isEmpty {
            add("原文提到试行或暂定安排。", "Sources mention a trial or a provisional arrangement.", trials)
        }
        for claim in claims {
            let times = weekdays.filter { matches(claim, [$0]) }
            let common = sources.filter { matches($0, times) }
            if !common.isEmpty {
                add("时间安排有相同的星期表述，是否每周重复仍需核对。",
                    "The weekday matches. Confirm whether it repeats weekly.", common + [claim])
            }
            if matches(claim, durationTerms), durations.isEmpty, !trials.isEmpty, cautions.isEmpty {
                add("持续期限方面，现有措辞只支持试行。长期承诺证据不足，还需确认各段所指是同一事项。",
                    "The stated duration supports only a trial. A long-term commitment lacks evidence. Check whether the excerpts concern the same activity.",
                    trials + [claim])
            } else if matches(claim, durationTerms), !durations.isEmpty {
                add("原文有长期措辞，请核对所指事项和有效期。",
                    "Check the scope and validity of the long-term wording.", durations + [claim])
            } else {
                let exact = sources.filter { $0.text.contains(claim.text) }
                if !exact.isEmpty {
                    add("找到相同表述，仍需核实来源是否独立。",
                        "The wording matches. Check source independence.", exact + [claim])
                } else {
                    add("没有发现完整的相同表述，证据不足以自动确认这条主张。",
                        "No full wording match. This claim needs further evidence.", [claim])
                }
            }
        }
        if claims.isEmpty {
            add("未选取待核主张，仅列出获批摘录和措辞线索。",
                "No claim selected. Review the approved excerpts and wording cues.", inputs)
        }
        return results
    }
}

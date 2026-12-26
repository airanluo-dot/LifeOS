import Foundation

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

    var report: String {
        var lines: [String] = []
        if !observations.isEmpty {
            lines.append(chinese ? "本地模型判断（待核对）" : "Local model findings (unverified)")
            lines += observations.map { $0.statement + " " + markers($0.citations) }
            lines.append("")
        }
        lines.append(chinese ? "原文核对" : "Source comparison")
        lines += comparisons()
        lines.append("")
        lines.append(chinese ? "所引摘录" : "Sources")
        for input in inputs {
            let preview = input.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .replacingOccurrences(of: "[", with: "［")
                .replacingOccurrences(of: "]", with: "］")
            let clipped = preview.count > 180 ? String(preview.prefix(180)) + "…" : preview
            lines.append("[\(input.index)] " + clipped)
        }
        lines.append("")
        lines.append(chinese
            ? "只核对获批文本。未检查其他材料、原音或外部事实。重复引文不增加独立证据。"
            : "Only approved text was compared. Other material, original media and external facts remain unchecked. Repeated quotes are not independent evidence.")
        return lines.joined(separator: "\n")
    }

    private func markers(_ indices: [Int]) -> String {
        indices.map { "[\($0)]" }.joined(separator: " ")
    }

    private func comparisons() -> [String] {
        let claims = inputs.filter { ["claim", "memory"].contains($0.kind) }
        let sources = inputs.filter { !["claim", "memory", "review", "artifact", "run"].contains($0.kind) }
        let trialTerms = ["试行", "试用", "先试", "尝试", "暂时", "暂定", "trial", "try for", "temporary", "pilot"]
        let durationTerms = ["长期", "永久", "一直", "长久", "long-term", "long term", "permanent", "indefinite"]
        let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日", "周天",
                        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        let cautionTerms = ["不", "未", "取消", "改为", "改成", "否", "?", "？",
                            "not ", "never", "cancel", "instead", "changed", "except", "no "]
        func matches(_ item: ReviewInput, _ terms: [String]) -> Bool {
            let normalized = item.text.lowercased().replacingOccurrences(of: "星期", with: "周")
            return terms.contains { normalized.contains($0) }
        }
        let cautions = sources.filter { matches($0, cautionTerms) }
        let trials = sources.filter { matches($0, trialTerms) && !matches($0, cautionTerms) }
        let durations = sources.filter { matches($0, durationTerms) }
        var results: [String] = []
        if !cautions.isEmpty {
            results.append((chinese ? "原文含变更、疑问或否定措辞，请核查是否有反证。" : "Check possible changes, questions or negations for counterevidence.")
                + " " + markers(cautions.map(\.index)))
        }
        if !trials.isEmpty {
            results.append((chinese ? "原文提到试行或暂定安排。" : "Sources mention a trial or a provisional arrangement.")
                + " " + markers(trials.map(\.index)))
        }
        for claim in claims {
            let claimMark = markers([claim.index])
            let times = weekdays.filter { matches(claim, [$0]) }
            let common = sources.filter { matches($0, times) }
            if !common.isEmpty {
                results.append((chinese ? "时间安排有相同的星期表述，是否每周重复仍需核对。" : "The weekday matches. Confirm whether it repeats weekly.")
                    + " " + markers(common.map(\.index)) + " " + claimMark)
            }
            if matches(claim, durationTerms), durations.isEmpty, !trials.isEmpty, cautions.isEmpty {
                results.append((chinese ? "持续期限方面，现有措辞只支持试行。长期承诺证据不足。" : "The stated duration supports only a trial. A long-term commitment lacks evidence.")
                    + " " + markers(trials.map(\.index)) + " " + claimMark)
            } else if matches(claim, durationTerms), !durations.isEmpty {
                results.append((chinese ? "原文有长期措辞，请核对所指事项和有效期。" : "Check the scope and validity of the long-term wording.")
                    + " " + markers(durations.map(\.index)) + " " + claimMark)
            } else {
                let exact = sources.filter { $0.text.contains(claim.text) }
                if !exact.isEmpty {
                    results.append((chinese ? "找到相同表述，仍需核实来源是否独立。" : "The wording matches. Check source independence.")
                        + " " + markers(exact.map(\.index)) + " " + claimMark)
                } else {
                    results.append((chinese ? "没有发现完整的相同表述，证据不足以自动确认这条主张。" : "No full wording match. This claim needs further evidence.")
                        + " " + claimMark)
                }
            }
        }
        if claims.isEmpty {
            results.append((chinese ? "未选取待核主张，仅列出获批摘录和措辞线索。" : "No claim selected. Review the approved excerpts and wording cues.")
                + " " + markers(inputs.map(\.index)))
        }
        return results
    }
}

import Foundation
import LifeAgent

/// Build the hierarchy from explicit parent IDs, independent of execution order.
/// The decoder already rejects cycles. Recheck here to keep drawing bounded.
struct ControlTaskLine: Identifiable {
    var id: UUID { step.id }
    let step: StepRun
    let level: Int
    let children: Int

    static func visible(_ run: WorkflowRun, folded: Set<UUID>) -> [Self] {
        let groups = Dictionary(grouping: run.steps, by: \.parentID)
        var visited = Set<UUID>(), lines = [Self]()
        func render(_ parent: UUID?, depth: Int) {
            for step in groups[parent] ?? [] where visited.insert(step.id).inserted {
                lines.append(Self(step: step, level: depth, children: groups[step.id]?.count ?? 0))
                if !folded.contains(step.id) { render(step.id, depth: depth + 1) }
            }
        }
        render(nil, depth: 0)
        return lines
    }
}

struct ControlModelTotal: Identifiable {
    struct Key: Hashable {
        let provider: ModelProvider
        let model: String
    }

    let id: Key
    var calls = 0
    var measuredInput = 0
    var measuredOutput = 0
    var estimatedTokens = 0
    var reservedTokens = 0
    var knownCost = 0.0
    var unknownPrice = false
    var estimatedCost = false

    static func aggregate(_ run: WorkflowRun) -> [Self] {
        var byModel = [Key: Self]()
        for receipt in run.receipts where receipt.kind == .model {
            guard let provider = receipt.provider, receipt.state != .denied, receipt.state != .notSent else { continue }
            let id = Key(provider: provider, model: receipt.name)
            var entry = byModel[id] ?? Self(id: id)
            entry.calls += 1
            if let usage = receipt.usage {
                if usage.estimated { entry.estimatedTokens += usage.inputTokens + usage.outputTokens }
                else {
                    entry.measuredInput += usage.inputTokens
                    entry.measuredOutput += usage.outputTokens
                }
                if let price = usage.costUSD { entry.knownCost += price }
                else { entry.unknownPrice = true }
                entry.estimatedCost = entry.estimatedCost || usage.costEstimated
            } else {
                entry.reservedTokens += receipt.reservedTokens
                if receipt.state != .failed || receipt.error != "offline" { entry.unknownPrice = true }
            }
            byModel[id] = entry
        }
        return byModel.values.sorted {
            ($0.id.provider.rawValue, $0.id.model) < ($1.id.provider.rawValue, $1.id.model)
        }
    }
}

import Foundation

/// Derived solely from the selected checkpoint. Never persist a second billing
/// ledger or treat an unknown price as a reported zero.
public struct ControlUsage: Encodable, Sendable, Equatable {
    public let version = 1
    public let runID: UUID
    public let budget: ControlBudget
    public let spend: ControlSpend
    public let models: [ControlModelTotal]
    public let unresolved: [UUID]
    public let blockedByBudget: Bool

    public init(_ run: WorkflowRun) {
        runID = run.id
        budget = run.budget
        spend = run.spend
        models = ControlModelTotal.aggregate(run)
        unresolved = run.unsettled.map(\.id)
        blockedByBudget = (try? spend.check(budget)) == nil
    }
}

/// A provider and model pair is the unit used for display and CLI reporting.
/// Counts of estimated tokens are already covered by the reservations.
public struct ControlModelTotal: Identifiable, Sendable, Equatable, Encodable {
    public struct Key: Hashable, Sendable, Encodable {
        public let provider: ModelProvider
        public let model: String
    }

    public let id: Key
    public private(set) var calls = 0
    public private(set) var measuredInput = 0
    public private(set) var measuredOutput = 0
    public private(set) var estimatedTokens = 0
    public private(set) var reservedTokens = 0
    public private(set) var reportedCost: Double?
    public private(set) var estimatedCost: Double?
    public private(set) var unknownPrices = 0
    public private(set) var budgetCost: Double? = 0
    public private(set) var completed = 0

    public static func aggregate(_ run: WorkflowRun) -> [Self] {
        aggregate(run.receipts)
    }

    static func aggregate(_ receipts: [ControlReceipt]) -> [Self] {
        var byModel = [Key: Self]()
        for receipt in receipts where receipt.kind == .model {
            guard let provider = receipt.provider, receipt.countsAgainstBudget else { continue }
            let id = Key(provider: provider, model: receipt.name)
            var entry = byModel[id] ?? Self(id: id)
            entry.calls += 1
            if receipt.state == .completed { entry.completed += 1 }
            if receipt.holdsTokenReservation { entry.reservedTokens += receipt.reservedTokens }
            if let cost = receipt.budgetCostUSD { entry.budgetCost = entry.budgetCost.map { $0 + cost } }
            else { entry.budgetCost = nil }
            if let usage = receipt.usage {
                if usage.estimated { entry.estimatedTokens += usage.inputTokens + usage.outputTokens }
                else {
                    entry.measuredInput += usage.inputTokens
                    entry.measuredOutput += usage.outputTokens
                }
                if let price = usage.costUSD {
                    if usage.costEstimated { entry.estimatedCost = (entry.estimatedCost ?? 0) + price }
                    else { entry.reportedCost = (entry.reportedCost ?? 0) + price }
                } else { entry.unknownPrices += 1 }
            } else if receipt.state != .failed || receipt.error != "offline" {
                entry.unknownPrices += 1
            }
            byModel[id] = entry
        }
        return byModel.values.sorted {
            ($0.id.provider.rawValue, $0.id.model) < ($1.id.provider.rawValue, $1.id.model)
        }
    }
}

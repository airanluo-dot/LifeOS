import Foundation
import Testing
@testable import LifeAgent
@testable import LifeWorkspace

@Suite("Control Center · model accounting")
struct ControlCostPresentationTests {
    private func receipt(_ provider: ModelProvider, _ state: CallState, _ usage: ModelUsage?) -> ControlReceipt {
        ControlReceipt(id: UUID(), nodeID: UUID(), attempt: 1, kind: .model, name: "same-name",
                       provider: provider, fingerprint: String(repeating: "b", count: 64), startedMS: 1,
                       inputBytes: 128, reservedTokens: 1024, reservedCostUSD: 0.125,
                       external: true, state: state, usage: usage)
    }

    @Test func distinguishMeasuredEstimatedAndUnsettledCharges() throws {
        let priced = ModelUsage(inputTokens: 71, outputTokens: 10, estimated: false, costUSD: 0.0625, costEstimated: true)
        let partial = ModelUsage(inputTokens: 80, outputTokens: 20, estimated: true, costUSD: 0.25, costEstimated: false)
        let unknown = ModelUsage(inputTokens: 36, outputTokens: 1, estimated: false, costUSD: nil, costEstimated: false)
        let receipts = [receipt(.compatible, .completed, priced), receipt(.compatible, .failed, partial),
                        receipt(.compatible, .unknown, nil), receipt(.compatible, .notSent, nil),
                        receipt(.lmStudio, .completed, unknown), receipt(.lmStudio, .denied, nil)]
        let totals = ControlModelTotal.aggregate(receipts)
        #expect(totals.count == 2)
        let paid = try #require(totals.first { $0.id.provider == .compatible })
        #expect(paid.calls == 3 && paid.completed == 1 && paid.unknownPrices == 1)
        #expect(paid.measuredInput == 71 && paid.measuredOutput == 10)
        #expect(paid.estimatedTokens == 100 && paid.reservedTokens == 2048)
        #expect(paid.estimatedCost == 0.0625 && paid.reportedCost == 0.25 && paid.budgetCost == 0.4375)
        let local = try #require(totals.first { $0.id.provider == .lmStudio })
        #expect(local.calls == 1 && local.completed == 1 && local.unknownPrices == 1)
        #expect(local.reportedCost == nil && local.estimatedCost == nil && local.budgetCost == nil)
        #expect(controlMoney(0.00000000001).hasPrefix("< "))
        #expect(controlMoney(0) != controlMoney(nil))
    }
}

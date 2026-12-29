import Foundation
import Testing
@testable import LifeAgent
@testable import LifeWorkspace

@Suite("Per-delivery review in a reused window")
struct ControlConsentTests {
    @Test func consecutiveRequestsNeverShareACheckmark() throws {
        let profile = ModelProfile(provider: .compatible, endpoint: "https://api.example.org/v1", model: "synthetic")
        let agent = UUID(), node = WorkflowNode(name: "Read", agentID: agent)
        let root = UUID(), operation = UUID()
        let now = Date(timeIntervalSince1970: 10)
        func request(_ run: UUID, _ call: UUID, _ digest: String) throws -> DeliveryPreview {
            let input = ReviewInput(index: 1, kind: "audio", text: "Synthetic excerpt")
            let payload = ModelRequest(id: call, role: "Review", task: "Cite", inputs: [input])
            let prepared = try ModelGateway().prepare(profile: profile, request: payload)
            return DeliveryPreview(runID: run, agent: agent, node: node, request: prepared, inputs: [],
                                   fingerprint: digest, expires: now.addingTimeInterval(60))
        }
        let first = try request(root, operation, "a")
        let next = try request(root, UUID(), "b")
        var review = ControlDeliveryConsent()
        #expect(!review.matches(first))
        review.set(true, for: first)
        for other in [next, try request(root, UUID(), "a"), try request(root, operation, "b"),
                      try request(UUID(), operation, "a")] {
            #expect(!review.matches(other))
            let otherConsumed = review.consume(other, now: now)
            #expect(!otherConsumed)
        }
        let sent = review.consume(first, now: now)
        #expect(sent)
        let resent = review.consume(first, now: now)
        #expect(!resent)
        #expect(!review.matches(next))
        review.set(true, for: next)
        review.set(false, for: next)
        let revoked = review.consume(next, now: now)
        #expect(!revoked)
        review.set(true, for: next)
        let expired = review.consume(next, now: next.expires)
        #expect(!expired)
        #expect(!review.matches(next))
    }
}

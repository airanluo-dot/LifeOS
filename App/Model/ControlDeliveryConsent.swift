import Foundation
import LifeAgent

/// A sheet may be reused while two workers wait in the same window. A check
/// mark is valid only for the exact delivery the user was viewing at the time.
struct ControlDeliveryConsent: Sendable {
    private struct Selection: Equatable, Sendable {
        let run: UUID
        let operation: UUID
        let fingerprint: String

        init(_ preview: DeliveryPreview) {
            run = preview.runID
            operation = preview.id
            fingerprint = preview.fingerprint
        }
    }

    private var selected: Selection?

    func matches(_ preview: DeliveryPreview) -> Bool { selected == Selection(preview) }

    mutating func set(_ accepted: Bool, for preview: DeliveryPreview) {
        if accepted { selected = Selection(preview) }
        else if matches(preview) { selected = nil }
    }

    mutating func consume(_ preview: DeliveryPreview, now: Date = .now) -> Bool {
        guard matches(preview) else { return false }
        selected = nil
        return preview.expires > now
    }
}

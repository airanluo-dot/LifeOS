import Foundation
import LifeCore

/// The projection is linear in elapsed milliseconds. Calendar labels are derived independently;
/// a month on the ruler is an actual local month, never a fixed 30-day approximation.
struct ChronologyRuler {
    struct Mark: Sendable, Equatable {
        let time: Int64
        let template: String
    }

    static let civilRange: ClosedRange<Int64> = -62_135_596_800_000...253_402_300_799_999

    static func marks(start: Int64, end: Int64, unit: Double, calendar: Calendar = .current) -> [Mark] {
        guard unit.isFinite, unit > 0, end >= start else { return [] }
        let desired = 78 / unit
        if !civilRange.contains(start) || !civilRange.contains(end) || desired < 60_000 {
            let steps: [Int64] = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 15_000, 30_000]
            let step = steps.first { Double($0) >= desired } ?? (desired <= 60_000 ? 60_000 : maxIntegerStep(desired))
            let template = step < 1000 ? "!ss.SSS" : "!HH:mm:ss"
            var t = start - start % step
            var result: [Mark] = []
            while t <= end && result.count < 256 {
                if t >= start { result.append(Mark(time: t, template: template)) }
                let next = t.addingReportingOverflow(step)
                guard !next.overflow else { break }
                t = next.partialValue
            }
            return result
        }
        let day: Double = 86_400_000
        let strides: [(Calendar.Component, Int, Double, String)] = [
            (.minute, 1, 60_000, "!HH:mm"), (.minute, 2, 120_000, "!HH:mm"),
            (.minute, 5, 300_000, "!HH:mm"), (.minute, 10, 600_000, "!HH:mm"),
            (.minute, 15, 900_000, "!HH:mm"), (.minute, 30, 1_800_000, "!HH:mm"),
            (.hour, 1, 3_600_000, "!HH:mm"), (.hour, 2, 7_200_000, "!HH:mm"),
            (.hour, 3, 10_800_000, "!HH:mm"), (.hour, 6, 21_600_000, "!HH:mm"),
            (.hour, 12, 43_200_000, "!HH:mm"),
            (.day, 1, day, "MMMd"), (.day, 2, 2 * day, "MMMd"),
            (.weekOfYear, 1, 7 * day, "MMMd"), (.weekOfYear, 2, 14 * day, "MMMd"),
            (.month, 1, 30 * day, "MMMy"), (.month, 2, 60 * day, "MMMy"),
            (.month, 3, 90 * day, "MMMy"), (.month, 6, 182 * day, "MMMy"),
            (.year, 1, 365 * day, "y"), (.year, 2, 730 * day, "y"),
            (.year, 5, 1826 * day, "y"), (.year, 10, 3652 * day, "y"),
            (.year, 50, 18_262 * day, "y"), (.year, 100, 36_524 * day, "y"),
            (.year, 500, 182_621 * day, "y"), (.year, 1000, 365_242 * day, "y")
        ]
        guard let (component, count, _, template) = strides.first(where: { $0.2 >= desired }) ?? strides.last,
              let floor = calendar.dateInterval(of: component, for: start.instant)?.start else { return [] }
        let offset: Int
        switch component {
        case .minute, .hour: offset = calendar.component(component, from: floor)
        case .weekOfYear: offset = calendar.component(.weekOfYear, from: floor) - 1
        case .day: offset = calendar.ordinality(of: .day, in: .era, for: floor) ?? 0
        case .month: offset = calendar.component(.month, from: floor) - 1
        default: offset = calendar.component(.year, from: floor)
        }
        guard var stamp = calendar.date(byAdding: component, value: -(offset % count), to: floor) else { return [] }
        var ticks = [Mark]()
        for _ in 0..<256 {
            let time = Int64((stamp.timeIntervalSince1970 * 1000).rounded())
            if time > end { break }
            if time >= start { ticks.append(Mark(time: time, template: template)) }
            guard let next = calendar.date(byAdding: component, value: count, to: stamp), next > stamp else { break }
            stamp = next
        }
        return ticks
    }

    private static func maxIntegerStep(_ desired: Double) -> Int64 {
        guard desired.isFinite, desired < Double(Int64.max) else { return Int64.max }
        let value = pow(10, ceil(log10(max(1, desired))))
        return value < Double(Int64.max) ? Int64(value) : .max
    }
}

enum EventDateEditor {
    static func hasDate(_ content: Content?, kind: String) -> Bool {
        content?.occurredMS != nil || (content == nil && kind == "event")
    }

    /// Preserve a precise existing date when editing only the text. New minute-level picks
    /// cannot accidentally inherit invisible seconds and milliseconds from Date.now.
    static func apply(_ date: Date?, to body: inout Content, calendar: Calendar = .current) throws {
        guard let date else {
            body.occurredMS = nil
            body.timeZone = nil
            body.precision = nil
            body.uncertaintyMS = nil
            return
        }
        guard body.occurredMS?.instant != date else { return }
        guard let start = calendar.dateInterval(of: .minute, for: date)?.start else { throw LibraryError.invalidRange }
        let ms = (start.timeIntervalSince1970 * 1_000).rounded()
        guard ms.isFinite, ms >= Double(Int64.min), ms < Double(Int64.max) else { throw LibraryError.invalidRange }
        body.occurredMS = Int64(ms)
        body.timeZone = calendar.timeZone.identifier
        body.precision = "minute"
        body.uncertaintyMS = nil
    }
}

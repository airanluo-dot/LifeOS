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

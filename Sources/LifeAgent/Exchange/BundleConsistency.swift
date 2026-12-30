import Foundation
import LifeCore

/// Check relationships only when both ends are present. An exported run may
/// stand alone and an individual artifact never needs its source library.
enum BundleConsistency {
    private static let invalid = ControlFailure.invalidExchange

    /// Called after the enclosing bundle has checked group sizes, uniqueness
    /// and individual definitions. No catalog access, lookup or authority here.
    static func validate(_ bundle: ControlBundle, definitions: [ToolDefinition]) throws {
        let agents = Dictionary(uniqueKeysWithValues: bundle.agents.map { ($0.id, $0) })
        let graphs = Dictionary(uniqueKeysWithValues: bundle.workflows.map { ($0.id, $0) })
        let manifests = Dictionary(uniqueKeysWithValues: zip(definitions.map(\.id), bundle.tools))
        var known = Dictionary(uniqueKeysWithValues: ToolRegistry.builtins.map { ($0.id, $0) })
        for tool in definitions { known[tool.id] = tool }
        var offers: [UUID: Set<ToolGrant>] = [:]
        for graph in bundle.workflows {
            try Task.checkCancellation()
            var grants = Set<ToolGrant>()
            for node in graph.nodes {
                if node.kind == .tool {
                    guard let id = node.agentID, let tool = known[node.tool] else { throw invalid }
                    try tool.validateArguments(Data(node.arguments.utf8))
                    grants.insert(.init(agent: id, tool: node.tool))
                } else if node.offerTools, let id = node.agentID, let worker = agents[id] {
                    for name in worker.tools {
                        guard known[name] != nil else { throw invalid }
                        grants.insert(.init(agent: id, tool: name))
                    }
                }
            }
            offers[graph.id] = grants
        }

        var owners = [Reference: UUID]()
        let runs = Dictionary(uniqueKeysWithValues: bundle.runs.map { ($0.id, $0) })
        for run in bundle.runs {
            try Task.checkCancellation()
            try run.validate(library: run.workflow.library)
            let graph = graphs[run.workflow.object]
            try validate(run, graph: graph, agents: agents, offers: offers[run.workflow.object], manifests: manifests)
            for pin in run.outputs {
                guard owners.updateValue(run.id, forKey: pin) == nil else { throw invalid }
            }
        }
        for item in bundle.artifacts {
            try Task.checkCancellation()
            let record = item.record
            guard let name = record.content.fields["runID"], let id = UUID(uuidString: name),
                  owners[record.ref].map({ $0 == id }) ?? true else { throw invalid }
            if let run = runs[id] {
                let graph = graphs[run.workflow.object]
                let count = try checkOwner(of: record, run: run, graph: graph, agents: agents)
                try item.validate(sourceCount: count)
            } else {
                try item.validate()
            }
        }
    }

    private static func validate(_ run: WorkflowRun, graph: WorkflowDefinition?, agents: [UUID: AgentDefinition],
                                 offers: Set<ToolGrant>?, manifests: [String: ControlTool]) throws {
        if let graph {
            guard graph.name == run.name, graph.budget == run.budget, graph.nodes.count == run.steps.count,
                  run.respectsRoutes(in: graph) else {
                throw invalid
            }
            for (node, step) in zip(graph.nodes, run.steps) {
                guard node.id == step.id, node.kind == step.kind, node.name == step.name, node.parentID == step.parentID
                else { throw invalid }
                let worker = node.agentID.flatMap { agents[$0] }
                let memory = worker?.memory ?? []
                let assigned = (try node.selected(from: run.inputs) + memory).controlUnique()
                let derived = Set(step.lineage + step.feedbackInputs)
                guard derived.isSubset(of: run.inputs + memory),
                      worker?.allowed.map({ derived.union(assigned).isSubset(of: $0) }) ?? true else { throw invalid }
                if step.state == .completed {
                    // Direct selections and memory precede mapped inputs. Only
                    // tools can filter or reorder the result's source list.
                    guard step.lineage.starts(with: assigned),
                          step.kind == .tool || step.sources.starts(with: assigned) else { throw invalid }
                    if step.feedback == nil && !graph.edges.contains(where: { $0.to == node.id && $0.mapping != .orderOnly }) {
                        guard step.lineage == assigned else { throw invalid }
                    }
                }
            }
        }

        // The grant records only the last preview. Tool bindings include the
        // frozen catalog used for this graph, even after a resume at a gate.
        var names = Set<String>()
        for item in run.toolBindings {
            let name = try item.definition().id
            guard names.insert(name).inserted else { throw invalid }
            if let top = manifests[name] {
                guard top.manifest.utf8.elementsEqual(item.manifest.utf8) else { throw invalid }
            } else if graph != nil { throw invalid }
        }
        if run.attempt == 0 {
            guard run.receipts.isEmpty, run.outputs.isEmpty, names.isEmpty, run.approvedTools.isEmpty,
                  run.approvalID == nil, run.approvalDigest == nil else { throw invalid }
        } else {
            guard run.approvalID != nil, isDigest(run.approvalDigest),
                  offers.map({ Set($0.map(\.tool)) == names }) ?? true else { throw invalid }
        }
        var grants = Set<ToolGrant>()
        for value in run.approvedTools {
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { throw invalid }
            let grant = ToolGrant(agent: id, tool: String(parts[1]))
            guard names.contains(grant.tool), grants.insert(grant).inserted, offers?.contains(grant) ?? true else {
                throw invalid
            }
        }

        let nodes = Dictionary(uniqueKeysWithValues: (graph?.nodes ?? []).map { ($0.id, $0) })
        let calls = Dictionary(grouping: run.receipts, by: \.nodeID)
        var current = Set<Reference>()
        var completed = 0
        for step in run.steps {
            let node = nodes[step.id]
            let worker = node?.agentID.flatMap { agents[$0] }
            var hasProduct = false
            for call in calls[step.id] ?? [] {
                guard call.attempt <= step.attempt, isDigest(call.fingerprint),
                      call.resultDigest.map({ isDigest($0) }) ?? true,
                      call.kind == .model || (call.provider == nil && call.usage == nil) else { throw invalid }
                switch call.kind {
                case .model:
                    guard step.kind == .agent, let provider = call.provider, provider != .source,
                          call.external == (provider == .lmStudio || provider == .compatible),
                          worker.map({ $0.profile.model == call.name && $0.profile.provider == provider }) ?? true
                    else { throw invalid }
                case .comparison:
                    guard step.kind == .agent, call.name == "lifeos.source",
                          worker.map({ $0.profile.provider == .source }) ?? true else { throw invalid }
                case .tool:
                    guard names.contains(call.name), step.kind == .agent || step.kind == .tool else { throw invalid }
                    if let node, let worker {
                        guard worker.tools.contains(call.name),
                              node.kind == .tool ? node.tool == call.name : node.offerTools else { throw invalid }
                    }
                case .transform, .human, .organization:
                    let kinds: [NodeKind] = call.kind == .transform ? [.map, .condition, .loop] :
                        call.kind == .human ? [.approval] : [.organize]
                    guard kinds.contains(step.kind), call.name == step.kind.rawValue else { throw invalid }
                }
                if call.state == .completed {
                    guard call.finishedMS != nil, call.resultDigest != nil, call.outputBytes != nil else { throw invalid }
                    if step.kind != .agent || call.kind != .tool {
                        completed += 1
                        if call.attempt == step.attempt { hasProduct = true }
                    }
                }
            }
            if let pin = step.output {
                guard hasProduct, current.insert(pin).inserted else { throw invalid }
            }
        }
        guard run.state != .completed || run.steps.allSatisfy(\.state.finished),
              run.outputs.count <= completed, Set(run.inputs + [run.workflow]).isDisjoint(with: run.outputs),
              current.count == run.outputs.count || run.steps.contains(where: { $0.iteration > 1 })
        else { throw invalid }
    }

    private static func isDigest(_ text: String?) -> Bool {
        guard let text, text.utf8.count == 64 else { return false }
        return text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A loop keeps prior outputs, although only its most recent pass has
    /// per-step source lists. Do not invent an earlier list from the last pass.
    private static func checkOwner(of record: Record, run: WorkflowRun, graph: WorkflowDefinition?,
                                   agents: [UUID: AgentDefinition]) throws -> Int? {
        let content = record.content
        guard let raw = content.fields["stepID"], let id = UUID(uuidString: raw), let step = run.step(id),
              let position = run.outputs.firstIndex(of: record.ref), step.name == content.title,
              !run.steps.contains(where: { $0.id != id && $0.output == record.ref }) else { throw invalid }
        let rawFormat = content.fields["outputFormat"]
        let format = rawFormat.flatMap(AgentOutputFormat.init(rawValue:)) ?? .evidence
        let evidence = step.kind == .agent && format == .evidence
        let kind = evidence ? "artifact" : step.kind == .organize ? "selection" : ControlKind.result
        guard record.kind == kind, rawFormat == nil || step.kind == .agent else { throw invalid }
        let node = graph?.nodes.first { $0.id == id }
        let worker = node?.agentID.flatMap { agents[$0] }
        if step.kind == .agent, let worker {
            guard worker.format == format, content.fields["model"] == worker.profile.model,
                  content.fields["provider"] == worker.profile.provider.rawValue else { throw invalid }
            if let keys = worker.jsonKeys, !keys.isEmpty {
                try AgentOutputFormat.validateDocument(content.text, as: format, jsonKeys: keys)
            }
        }

        let latest = step.output == record.ref
        if !latest {
            guard step.iteration > 1 else { throw invalid }
            if graph != nil {
                let possible = Set(run.inputs + (worker?.memory ?? []) + Array(run.outputs.prefix(position)))
                guard Set(content.links).isSubset(of: possible) else { throw invalid }
            }
        } else if kind == "selection" {
            guard content.links == step.sources else { throw invalid }
        } else {
            let expected = kind == "artifact" ? (step.sources + step.lineage).controlUnique() : step.lineage
            guard content.links.starts(with: expected),
                  Set(content.links.dropFirst(expected.count)).isSubset(of: run.outputs.prefix(position)) else {
                throw invalid
            }
            if let graph {
                let parents = try mappedOutputs(of: step, in: run, graph: graph)
                guard content.links == (expected + parents).controlUnique() else { throw invalid }
            }
        }

        // Model receipts cover the provider response. A selection's payload
        // contains library IDs that can change in a fork. Other final receipts
        // cover the exact UTF-8 text and can also be checked across libraries.
        let bytes = Data(content.text.utf8)
        let checksum = digest(bytes)
        let matched = run.receipts.contains { call in
            guard call.nodeID == id, call.state == .completed, !latest || call.attempt == step.attempt,
                  step.kind != .agent || call.kind != .tool else { return false }
            if call.kind == .model {
                return call.provider?.rawValue == content.fields["provider"] &&
                    call.name == content.fields["model"] && (evidence || call.outputBytes == bytes.count)
            }
            if call.kind == .organization { return true }
            if call.kind == .comparison && (!evidence || content.fields["provider"] != "source") { return false }
            return call.outputBytes == bytes.count && call.resultDigest == checksum
        }
        guard matched else { throw invalid }
        return latest ? step.sources.count : nil
    }

    /// The run contains only the most recent port values. Follow the same
    /// input order and conditional routing as ControlPlan.material. Only an
    /// output or finding transmits a prior product alongside source lineage.
    private static func mappedOutputs(of step: StepRun, in run: WorkflowRun,
                                      graph: WorkflowDefinition) throws -> [Reference] {
        var parents = [Reference]()
        if let feedback = step.feedback { parents.append(feedback) }
        for edge in graph.edges where edge.to == step.id && (edge.mapping == .output || edge.mapping == .findings) {
            guard let prior = run.step(edge.from), prior.state.finished else { throw invalid }
            if prior.state == .skipped { continue }
            if edge.route != .always {
                guard let branch = prior.branch else { throw invalid }
                if branch != (edge.route == .whenTrue) { continue }
            }
            guard let output = prior.output else { throw invalid }
            parents.append(output)
        }
        return parents
    }
}

extension BundleConsistency {
    private static func validModel(_ name: String, provider: ModelProvider) -> Bool {
        switch provider {
        case .source: return name == "source"
        case .apple: return name == "default"
        case .lmStudio, .compatible: return ModelProfile.isModelID(name)
        }
    }

    static func validate(_ record: Record, sourceCount: Int?) throws {
        let body = record.content
        guard Set(body.links).count == body.links.count,
              !body.links.contains(where: { $0.object == record.id }),
              !["excluded", "quarantined", "lockedOut"].contains(body.fields["memory"] ?? "") else { throw invalid }

        if record.kind == ControlKind.result {
            guard body.text.utf8.count <= 1_048_576, body.fragments.isEmpty, body.payload == nil else { throw invalid }
            if let raw = body.fields["outputFormat"] {
                guard let format = AgentOutputFormat(rawValue: raw), format != .evidence,
                      let provider = body.fields["provider"].flatMap(ModelProvider.init(rawValue:)), provider != .source,
                      let model = body.fields["model"], validModel(model, provider: provider),
                      body.fields["facts"] == "unverified" else { throw invalid }
                try AgentOutputFormat.validateDocument(body.text, as: format)
                if format == .json {
                    var remaining = ExchangeBudget.maximumValues
                    try ExchangeBudget().json(body.text).inspect(remaining: &remaining)
                }
            } else if body.fields["provider"] != nil || body.fields["model"] != nil {
                throw invalid
            }
            return
        }

        // Data is encoded as a base64 JSON string by Record. Decode its inner
        // document with the same depth, key and duplicate limits before Codable.
        guard let bytes = body.payload, bytes.count <= ControlExchange.maximumJSONBytes,
              let json = String(validating: bytes, as: UTF8.self),
              case let .object(fields) = try ExchangeBudget().json(json) else { throw invalid }
        var remaining = ExchangeBudget.maximumValues
        try ExchangeValue.object(fields).inspect(remaining: &remaining)

        if record.kind == "selection" {
            guard body.text.isEmpty, body.fragments.isEmpty, !body.links.isEmpty,
                  body.fields["selection"] == "1", validPins(body.links, library: record.library),
                  Set(fields.keys) == ["items", "excluded"], case let .array(items) = fields["items"],
                  items.allSatisfy({ value in
                      guard case let .object(entry) = value else { return false }
                      return Set(entry.keys).isSubset(of: ["library", "object", "revision", "fragment"])
                  }), try CollectionState(restoring: body).excluded.isEmpty else { throw invalid }
            return
        }

        guard body.text.utf8.count <= 524_288, !body.fragments.isEmpty,
              body.fields["outputFormat"].map({ $0 == "evidence" }) ?? true,
              body.fields["verification"] == "source", body.fields["facts"] == "unverified",
              body.fields["scope"] == "selectedTextOnly",
              let provider = body.fields["provider"].flatMap(ModelProvider.init(rawValue:)),
              let model = body.fields["model"], validModel(model, provider: provider),
              Set(fields.keys) == ["entries", "version"], fields["version"] == .literal("1"),
              case let .array(entries) = fields["entries"], entries.count == body.fragments.count else { throw invalid }
        let findings = try JSONDecoder().decode(FindingIndex.self, from: bytes)
        guard findings.entries.count == body.fragments.count,
              findings.entries.last?.origin == .comparison,
              (findings.entries.first?.origin == .model) == (provider != .source) else { throw invalid }
        let units = Array(body.text.utf16)
        let limit = min(body.links.count, sourceCount ?? 64)
        var priorEnd = 0
        for (i, entry) in findings.entries.enumerated() {
            let part = body.fragments[i]
            guard case let .object(raw) = entries[i], Set(raw.keys) == ["fragment", "origin", "citations"],
                  raw["citations"] == .array(entry.citations.map { .literal(String($0)) }),
                  part.id == entry.fragment,
                  entry.origin != .model || (provider != .source && (i == 0 || findings.entries[i - 1].origin == .model)),
                  !entry.citations.isEmpty, Set(entry.citations).count == entry.citations.count,
                  entry.citations.allSatisfy({ $0 > 0 && $0 <= limit }),
                  case let .text(_, start, length, prefix, suffix) = part.anchor,
                  start > priorEnd, start <= units.count, length > 0, length <= units.count - start,
                  prefix == "\n", units[start - 1] == 10,
                  suffix == entry.citations.map({ " [\($0)]" }).joined(),
                  units[start..<(start + length)].elementsEqual(part.quote.utf16) else { throw invalid }
            let end = start + length
            guard suffix.utf16.count < units.count - end,
                  units[end...].starts(with: suffix.utf16), units[end + suffix.utf16.count] == 10 else { throw invalid }
            priorEnd = end + suffix.utf16.count
        }
    }
}

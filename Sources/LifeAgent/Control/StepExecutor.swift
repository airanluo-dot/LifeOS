import Foundation
import LifeCore
import Synchronization

/// Only compiled host adapters can be supplied here. There is no dynamic dispatch
/// from imported manifests. The production initializer always uses ModelGateway.
typealias ModelOperation = @Sendable (
    PreparedModelRequest, @escaping ModelAuthorization, @escaping ModelStream
) async throws -> ModelReply

struct ExecutionIssue: Sendable, Error {
    let code: String
    let state: StepState
    let status: Int?
    let retryMS: Int64?

    init(_ error: any Error) {
        if let issue = error as? ExecutionIssue { self = issue; return }
        let model = error as? ModelError
        status = model?.httpStatus
        let delay = model?.retryAfterSeconds ?? (model?.kind == .rateLimited ? 60 : nil)
        retryMS = delay.map { controlTime() + Int64(max(0, min($0, 604_800))) * 1_000 }
        if let model {
            code = model.code
            switch model.kind {
            case .offline, .rateLimited: state = .waitingExternal
            case .outcomeUnknown: state = .reconciling
            case .cancelled: state = .paused
            default: state = .failed
            }
        } else if let problem = error as? ControlFailure {
            code = problem.rawValue
            switch problem {
            case .revoked, .expired, .timedOut: state = .paused
            case .declined: state = .cancelled
            case .reconciliationRequired: state = .reconciling
            default: state = .failed
            }
        } else if let problem = error as? ToolboxError {
            code = problem.rawValue
            state = .failed
        } else if let problem = error as? LibraryError {
            code = problem == .conflict ? ControlFailure.stalePreview.rawValue : ControlFailure.unavailable.rawValue
            state = .failed
        } else if error is CancellationError {
            code = ControlFailure.revoked.rawValue
            state = .paused
        } else {
            code = (error as? ReviewError)?.rawValue ?? ControlFailure.persistence.rawValue
            state = .failed
        }
    }
}

private struct ActionBinding: Encodable {
    let run: UUID
    let operation: UUID
    let actor: UUID?
    let node: UUID
    let attempt: Int
    let purpose: CallKind
    let action: String
    let destination: String?
    let payload: String
    let inputs: [Reference]
    let approval: String
}

private final class DispatchMarker: Sendable {
    private enum State { case pending, dispatched, closed }
    private let state = Mutex(State.pending)

    func begin() throws {
        try state.withLock { state in
            guard state == .pending else { throw ControlFailure.duplicate }
            state = .dispatched
        }
    }

    /// A late adapter cannot cross the dispatch boundary after a timeout.
    /// If it has crossed already, retain its reservation until settled.
    func close() -> Bool {
        state.withLock { state in
            if state == .pending { state = .closed }
            return state == .dispatched
        }
    }
}

/// Do not make a window, a worker slot or a write depend on a provider
/// honouring Task cancellation. The detached result has no path to publish.
private func awaitExternal<T: Sendable>(timeout: Int? = nil,
                                        call: @escaping @Sendable () async throws -> T) async throws -> T {
    let (stream, output) = AsyncStream<Result<T, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let job = Task {
        do { try Task.checkCancellation(); output.yield(.success(try await call())) }
        catch { output.yield(.failure(error)) }
    }
    let timer = timeout.map { seconds in
        Task {
            do {
                try await Task.sleep(for: .seconds(seconds))
                output.yield(.failure(ControlFailure.timedOut))
            } catch {}
        }
    }
    defer {
        output.finish()
        job.cancel()
        timer?.cancel()
    }
    for await reply in stream { return try reply.get() }
    throw CancellationError()
}

struct StepExecutor: Sendable {
    let plan: ControlPlan
    let registry: ToolRegistry
    let permit: ExecutionPermit
    let approval: ControlApproval
    let journal: RunJournal
    let perform: ModelOperation
    let approveDelivery: DeliveryConfirmation
    let stream: @Sendable (StreamProgress) -> Void

    func execute(_ node: WorkflowNode) async throws {
        try permit.check()
        let run = await journal.snapshot.value
        guard let step = run.step(node.id), step.state == .running, let digest = run.approvalDigest
        else { throw ControlFailure.invalidRun }
        let material = try await plan.material(for: node, in: run)
        try permit.check()
        let job = Operation(host: self, node: node, step: step, approvalDigest: digest, runID: run.id,
                            material: material, worker: plan.agent(node))
        try await job.execute()
    }

    private struct Operation: Sendable {
        let host: StepExecutor
        let node: WorkflowNode
        let step: StepRun
        let approvalDigest: String
        let runID: UUID
        let material: StepMaterial
        let worker: AgentDefinition?

        private func proposed(_ kind: CallKind, name: String, payload: Data,
                              request: PreparedModelRequest? = nil, bytes: Int? = nil) throws -> ControlReceipt {
            let id = request?.id ?? UUID()
            let binding = ActionBinding(run: runID, operation: id, actor: worker?.id, node: node.id,
                                        attempt: step.attempt, purpose: kind, action: name,
                                        destination: request?.destination?.absoluteString, payload: digest(payload),
                                        inputs: material.scope.inputs, approval: approvalDigest)
            return ControlReceipt(id: id, nodeID: node.id, attempt: step.attempt, kind: kind, name: name,
                                  provider: request?.profile.provider, fingerprint: digest(try controlData(binding)),
                                  startedMS: controlTime(), inputBytes: bytes ?? material.bytes,
                                  reservedTokens: request?.maximumTokens ?? 0,
                                  reservedCostUSD: request?.maximumCostUSD,
                                  external: request?.profile.usesNetwork == true, state: .reserved)
        }

        func execute() async throws {
            switch node.kind {
            case .agent:
                guard let worker, worker.format != .evidence || !material.inputs.isEmpty,
                      material.inputs.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                else { throw ControlFailure.invalidScope }
                if worker.profile.provider == .source { try await compare() }
                else { try await infer(worker) }
            case .tool:
                guard let worker else { throw ControlFailure.invalidDefinition }
                let session = try await open([node.tool], for: worker)
                do {
                    let _ = try await invoke(.init(name: node.tool, arguments: Data(node.arguments.utf8)),
                                             session: session, final: true)
                    await session.revoke()
                } catch { await session.revoke(); throw error }
            case .condition, .map, .loop, .approval, .organize: try await transform()
            }
        }

        private func open(_ names: Set<String>, for agent: AgentDefinition) async throws -> ToolSession {
            try host.permit.check()
            guard !material.sources.isEmpty, names.isSubset(of: agent.tools),
                  names.allSatisfy({ host.approval.tools.contains(ToolGrant(agent: agent.id, tool: $0)) })
            else { throw ControlFailure.toolDenied }
            return try await host.registry.open(
                inputs: material.sources, tools: names, maxCalls: max(1, host.plan.workflow.value.budget.maxToolCalls),
                validFor: min(3_600, host.permit.expires.timeIntervalSinceNow),
                expected: host.plan.tools.filter { names.contains($0.id) }
            )
        }

        private func invoke(_ call: ModelToolCall, session: ToolSession, final: Bool) async throws -> ToolResult {
            guard let worker, host.approval.tools.contains(ToolGrant(agent: worker.id, tool: call.name)),
                  session.definitions.contains(where: { $0.id == call.name }) else { throw ControlFailure.toolDenied }
            var receipt = try proposed(.tool, name: call.name, payload: call.arguments,
                                       bytes: material.sourceBytes + call.arguments.count)
            try await host.journal.reserve(receipt, scope: material.scope)
            do {
                try host.permit.check()
                let result = try await session.invoke(name: call.name, arguments: call.arguments)
                try host.permit.check()
                guard Set(result.references).isSubset(of: material.sources) else { throw ControlFailure.invalidScope }
                receipt.state = .completed
                receipt.resultDigest = result.digest
                receipt.finishedMS = controlTime()
                receipt.outputBytes = result.bytes
                if final {
                    let product = try await output(kind: ControlKind.result, content: Content(title: node.name, text: result.text),
                                                   sources: result.references)
                    try await host.journal.complete(node, receipt: receipt, scope: material.scope, product: product)
                } else {
                    try await host.journal.settled(receipt)
                }
                return result
            } catch {
                try await failed(receipt, error: error)
                throw error
            }
        }

        private func compare() async throws {
            var receipt = try proposed(.comparison, name: "lifeos.source", payload: controlData(material.inputs),
                                       bytes: material.sourceBytes)
            try await host.journal.reserve(receipt, scope: material.scope)
            do {
                let (product, bytes) = try await report([])
                receipt.resultDigest = digest(bytes)
                receipt.outputBytes = bytes.count
                receipt.finishedMS = controlTime()
                receipt.state = .completed
                try await host.journal.complete(node, receipt: receipt, scope: material.scope, product: product)
            } catch {
                try await failed(receipt, error: error)
                throw error
            }
        }

        private func report(_ findings: [ModelFinding]) async throws -> (StepProduct, Data) {
            if !findings.isEmpty {
                try ReviewPrompt.validate(findings, inputs: material.inputs)
                if worker?.verbatimEvidence == true { try ReviewPrompt.validateQuotes(findings, inputs: material.inputs) }
            }
            let report = SourceReview(inputs: material.inputs, observations: findings)
            let (text, fragments, index) = report.render(remote: worker?.profile.isRemote == true)
            let bytes = Data(text.utf8)
            guard bytes.count <= 524_288 else { throw ControlFailure.budgetExceeded }
            let fields = ["verbatimEvidence": String(!findings.isEmpty && worker?.verbatimEvidence == true),
                          "model": worker?.profile.model ?? "source", "provider": worker?.profile.provider.rawValue ?? "source",
                          "verification": "source", "facts": "unverified", "scope": "selectedTextOnly"]
            let content = Content(title: node.name, text: text, fragments: fragments, links: material.sources,
                                  fields: fields, payload: try controlData(index))
            return (try await output(kind: "artifact", content: content, sources: material.sources), bytes)
        }

        private func transform() async throws {
            let kind: CallKind = node.kind == .organize ? .organization : node.kind == .approval ? .human : .transform
            var receipt = try proposed(kind, name: node.kind.rawValue, payload: controlData(node))
            try await host.journal.reserve(receipt, scope: material.scope)
            do {
                let values = material.values
                var branch: Bool?
                var repeatBody: Set<UUID>?
                var content: Content
                var resultKind = ControlKind.result
                switch node.kind {
                case .organize:
                    guard !material.sources.isEmpty else { throw ControlFailure.invalidScope }
                    var selection = CollectionState()
                    for pin in material.sources { selection.add(pin) }
                    content = try selection.frozen(title: node.name)
                    resultKind = "selection"
                case .approval:
                    guard host.approval.gate == node.id else { throw ControlFailure.approvalRequired }
                    content = Content(title: node.name, text: values.joined(separator: "\n"))
                case .condition:
                    let matched = try node.matches(values)
                    branch = matched
                    content = Content(title: node.name, text: matched ? "true" : "false")
                case .loop:
                    let again = try node.matches(values) && step.iteration < node.iterations
                    if again { repeatBody = host.plan.graph.bodies[node.id] }
                    branch = again
                    content = Content(title: node.name, text: values.joined(separator: "\n"))
                case .map:
                    content = Content(title: node.name, text: try node.mapValues(values))
                default: throw ControlFailure.invalidGraph
                }
                guard content.text.utf8.count <= 1_048_576 else { throw ControlFailure.budgetExceeded }
                let product = try await output(kind: resultKind, content: content, sources: material.sources, branch: branch)
                let data = content.payload ?? Data(content.text.utf8)
                receipt.outputBytes = data.count
                receipt.resultDigest = digest(data)
                receipt.finishedMS = controlTime()
                receipt.state = .completed
                try await host.journal.complete(node, receipt: receipt, scope: material.scope,
                                                product: product, repeatBody: repeatBody)
            } catch {
                try await failed(receipt, error: error)
                throw error
            }
        }

        private func output(kind: String, content: Content, sources: [Reference],
                            branch: Bool? = nil) async throws -> StepProduct {
            var content = content
            if kind != "selection" {
                content.links = (content.links + material.lineage + material.parents).controlUnique()
            }
            content.fields["runID"] = runID.uuidString
            content.fields["stepID"] = node.id.uuidString
            content.fields["control"] = "1"
            let library = host.plan.library
            let space: Space
            if let source = material.lineage.first { space = try await library.read(source).space }
            else { space = .personal }
            let id = UUID(), revision = UUID()
            let ref = Reference(library: library.id, object: id, revision: revision)
            let change = Change.insert(id: id, revision: revision, kind: kind, space: space, content: content)
            return StepProduct(output: ref, change: change, sources: sources,
                               lineage: material.lineage, branch: branch)
        }

        private func infer(_ agent: AgentDefinition) async throws {
            let names = Set(agent.tools.filter { node.offerTools && host.approval.tools.contains(.init(agent: agent.id, tool: $0)) })
            let session = names.isEmpty ? nil : try await open(names, for: agent)
            do {
                try await rounds(agent, session: session)
                await session?.revoke()
            } catch { await session?.revoke(); throw error }
        }

        private func rounds(_ agent: AgentDefinition, session: ToolSession?) async throws {
            var results = material.mapped
            for round in 0...agent.environment.maxToolRounds {
                try host.permit.check()
                let tools = round < agent.environment.maxToolRounds ? (session?.definitions.map(\.modelTool) ?? []) : []
                let quoteRule = agent.verbatimEvidence == true
                    ? "List each citable source once in original order. For each, copy an exact contiguous quote as statement, with a single citation for that source. No paraphrases, prefixes or quotation marks."
                    : ""
                let job = [agent.task, node.instruction, quoteRule].filter { !$0.isEmpty }.joined(separator: "\n")
                let request = ModelRequest(role: agent.role, task: job, inputs: material.inputs, tools: tools,
                                           toolResults: results, format: agent.format, jsonKeys: agent.jsonKeys ?? [])
                let prepared = try ModelGateway().prepare(profile: agent.profile, request: request)
                let bytes = request.inputs.reduce(0) { $0 + $1.text.utf8.count } + results.reduce(0) { $0 + $1.utf8.count }
                guard bytes <= agent.environment.maxInputBytes else { throw ControlFailure.budgetExceeded }
                var receipt = try proposed(.model, name: agent.profile.model, payload: prepared.payload,
                                           request: prepared, bytes: prepared.payload.count)
                if agent.profile.usesNetwork {
                    try await confirm(prepared, receipt: receipt, agent: agent)
                }
                try await host.journal.reserve(receipt, scope: material.scope)
                let dispatched = DispatchMarker()
                let reply: ModelReply
                do {
                    let check = receipt
                    reply = try await response(prepared, receipt: check, dispatched: dispatched)
                    try host.permit.check()
                    receipt.usage = reply.usage
                    receipt.resultDigest = digest(reply.receipt)
                    if let document = reply.document { receipt.outputBytes = document.utf8.count }
                    else {
                        receipt.outputBytes = try controlData(reply.findings).count +
                            reply.toolCalls.reduce(0) { $0 + $1.arguments.count }
                    }
                    receipt.state = .completed
                    receipt.finishedMS = controlTime()
                    try receipt.validate()
                    if reply.toolCalls.isEmpty {
                        let product: StepProduct
                        if agent.format == .evidence {
                            guard !reply.findings.isEmpty, reply.document == nil else { throw ModelError(.invalidResponse) }
                            (product, _) = try await report(reply.findings)
                        } else {
                            guard let body = reply.document, reply.findings.isEmpty else { throw ModelError(.invalidResponse) }
                            try AgentOutputFormat.validateDocument(body, as: agent.format, jsonKeys: request.jsonKeys)
                            let fields = ["outputFormat": agent.format.rawValue, "facts": "unverified",
                                          "model": agent.profile.model, "provider": agent.profile.provider.rawValue]
                            product = try await output(kind: ControlKind.result,
                                content: Content(title: node.name, text: body, fields: fields), sources: material.sources)
                        }
                        try await host.journal.complete(node, receipt: receipt, scope: material.scope, product: product)
                        return
                    }
                    guard reply.document == nil, reply.findings.isEmpty, reply.toolCalls.count <= 8, !tools.isEmpty,
                          reply.toolCalls.allSatisfy({ call in tools.contains { $0.name == call.name } })
                    else { throw ControlFailure.toolDenied }
                    try await host.journal.settled(receipt)
                } catch {
                    let provider = error as? ModelError
                    let ambiguous = provider.map { [.timedOut, .cancelled, .outcomeUnknown].contains($0.kind) }
                        ?? (receipt.state != .completed)
                    let sent = dispatched.close()
                    let unclear = receipt.external && sent && ambiguous
                    let unsent = receipt.external && !sent && receipt.state == .reserved
                    try await failed(receipt, error: error, state: unclear ? .unknown : unsent ? .notSent : .failed)
                    if unclear { throw ModelError(.outcomeUnknown) }
                    throw error
                }
                guard let session else { throw ControlFailure.toolDenied }
                for call in reply.toolCalls {
                    let received = try await invoke(call, session: session, final: false)
                    results.append(received.text)
                }
            }
            throw ControlFailure.budgetExceeded
        }

        private func confirm(_ prepared: PreparedModelRequest, receipt: ControlReceipt, agent: AgentDefinition) async throws {
            guard prepared.profile.isRemote ? host.approval.requestRemoteApproval : host.approval.loopback
            else { throw ControlFailure.approvalRequired }
            let preview = DeliveryPreview(runID: runID, agent: agent.id, node: node, request: prepared,
                                          inputs: material.scope.inputs, fingerprint: receipt.fingerprint,
                                          expires: host.permit.expires)
            try await host.journal.waiting(node.id, true)
            let confirm = host.approveDelivery
            let accepted = try await awaitExternal { try await confirm(preview) }
            try host.permit.check()
            guard accepted else {
                host.permit.stop(.cancelled)
                var denied = receipt
                denied.state = .denied
                denied.finishedMS = controlTime()
                denied.error = ControlFailure.declined.rawValue
                let event = denied
                try await host.journal.write("delivery.denied", check: false) { $0.receipts.append(event) }
                throw ControlFailure.declined
            }
            try await host.journal.waiting(node.id, false)
        }

        private func response(_ request: PreparedModelRequest, receipt: ControlReceipt,
                              dispatched: DispatchMarker) async throws -> ModelReply {
            let journal = host.journal, permit = host.permit, perform = host.perform
            let stream = host.stream, scope = material.scope, nodeID = node.id, root = runID
            // Signal the start of a new round before any provider fragment. The
            // host clears the previous round even if no text arrives this time.
            stream(StreamProgress(runID: root, nodeID: nodeID, callID: request.id, delta: ""))
            return try await awaitExternal(timeout: request.profile.timeoutSeconds) {
                try await perform(request, {
                    try await journal.checkDelivery(receipt, scope: scope)
                    try permit.check()
                    try dispatched.begin()
                }, { text in
                    guard (try? permit.check()) != nil else { return }
                    stream(StreamProgress(runID: root, nodeID: nodeID, callID: request.id, delta: text))
                })
            }
        }

        private func failed(_ receipt: ControlReceipt, error: any Error, state: CallState = .failed) async throws {
            let issue = ExecutionIssue(error)
            var final = receipt
            final.state = state
            final.error = issue.code
            if final.kind == .model, final.external, state != .notSent, final.usage == nil,
               let cost = (error as? ModelError)?.reportedCostUSD, (0...1_000_000).contains(cost) {
                // A rejected result is never an artifact. A reported charge is
                // still evidence, while unknown tokens retain their reservation.
                final.usage = ModelUsage(inputTokens: 0, outputTokens: 0, estimated: true,
                                         costUSD: cost, costEstimated: false)
            }
            final.finishedMS = controlTime()
            final.httpStatus = issue.status
            final.retryMS = issue.retryMS
            let journal = host.journal
            let settlement = final
            try await Task { try await journal.settled(settlement) }.value
        }
    }
}

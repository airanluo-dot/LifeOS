import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Suite("Control Center · native host and window lifecycle")
struct ControlSessionTests {
    private func wait(until predicate: @MainActor () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while !predicate(), .now < end { try await Task.sleep(for: .milliseconds(30)) }
        try #require(predicate())
    }

    @Test func provisionalTextIsScopedToOneModelCallAndIgnoresRetiredFragments() {
        let first = UUID(), second = UUID(), other = UUID()
        var preview = ProvisionalModelText()
        var independent = ProvisionalModelText()
        preview.receive(callID: first, delta: "")
        preview.receive(callID: first, delta: "round one")
        preview.receive(callID: first, delta: " only")
        #expect(preview.text == "round one only")
        independent.receive(callID: other, delta: "parallel node")
        preview.receive(callID: second, delta: "")
        #expect(preview.text.isEmpty)
        preview.receive(callID: first, delta: "late old text")
        preview.receive(callID: second, delta: "round two")
        #expect(preview.text == "round two")
        #expect(independent.text == "parallel node")
        preview.receive(callID: second, delta: String(repeating: "a", count: 8_200))
        #expect(preview.text.count == 8_192)
    }

    @Test func restoredFileAtTheSameCatalogPathCannotReuseCredentialScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Scope-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("archive")
        let retired = root.appendingPathComponent("retired")
        let originalLocation: LibraryLocation
        let folder: URL
        do {
            let shelf = LibraryShelf(root: root)
            let original = try await shelf.create(name: "Synthetic")
            originalLocation = original.location
            folder = original.url
            _ = try await original.store.commit([.create(kind: "note", content: Content(title: "Fixture"))],
                                                reason: "Fixture")
            try await original.store.export(to: archive)
            await original.control.shutdown()
        }
        do {
            let shelf = LibraryShelf(root: root)
            let normal = try await shelf.reopen(originalLocation.id)
            #expect(normal.location.credentialScope != nil)
            #expect(normal.location.credentialScope == originalLocation.credentialScope)
            #expect(normal.location.physicalIdentity == originalLocation.physicalIdentity)
            await normal.control.shutdown()
        }
        let manager = FileManager.default
        try manager.moveItem(at: folder, to: retired)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let restored = try await Library.restore(from: archive, to: folder.appendingPathComponent("Library.sqlite"))
            #expect(restored.id == originalLocation.libraryID)
            #expect(restored.credentialCopyMarker != originalLocation.physicalIdentity?.marker)
        }
        let freshShelf = LibraryShelf(root: root)
        let restored = try await freshShelf.reopen(originalLocation.id)
        #expect(restored.location.id == originalLocation.id) // window routing remains stable
        #expect(restored.location.libraryID == originalLocation.libraryID)
        #expect(restored.location.credentialScope != nil)
        #expect(restored.location.credentialScope != originalLocation.credentialScope)
        #expect(restored.location.physicalIdentity != originalLocation.physicalIdentity)
        let nextShelf = LibraryShelf(root: root)
        let next = try await nextShelf.reopen(originalLocation.id)
        #expect(next.location.credentialScope == restored.location.credentialScope)
        await restored.control.shutdown()
        await next.control.shutdown()
    }

    @Test func legacyCatalogWithoutPhysicalIdentityDoesNotReuseItsOldKeychainIdentifier() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LegacyScope-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old: LibraryLocation
        do {
            let shelf = LibraryShelf(root: root)
            let initial = try await shelf.create(name: "Synthetic")
            old = initial.location
            await initial.control.shutdown()
        }
        let catalog = root.appendingPathComponent("Libraries.json")
        var rows = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [[String: Any]])
        rows[0].removeValue(forKey: "credentialScope")
        rows[0].removeValue(forKey: "physicalIdentity")
        try JSONSerialization.data(withJSONObject: rows).write(to: catalog, options: .atomic)
        let shelf = LibraryShelf(root: root)
        let reopened = try await shelf.reopen(old.id)
        #expect(reopened.location.credentialScope != nil && reopened.location.credentialScope != old.id)
        #expect(reopened.location.credentialScope != old.credentialScope)
        #expect(reopened.location.physicalIdentity != nil)
        await reopened.control.shutdown()
    }

    @Test func nativeStudyUsesTheSecondOccurrenceAndOnlyAsksForPendingPermissions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Study-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = LibraryShelf(root: root)
        let library = try await shelf.create(name: "Synthetic", sample: true)
        let host = library.control
        let first = UUID(), next = UUID()
        host.attach(window: first, to: library)
        host.attach(window: next, to: library)
        defer { host.detach(window: next) }
        await host.show(window: first)
        let pins = try await ControlInputDraft.example(in: library.store)
        #expect(pins.count == 3)
        let recording = try await library.store.read(pins[0])
        #expect(pins[0] == recording.ref(recording.content.fragments[1].id))
        var inputs = ControlInputDraft(selection: [pins[0], pins[0], pins[2]])
        inputs.add(pins[1])
        inputs.move(2, by: -1)
        #expect(inputs.inputs == pins)
        let hits = try await ControlInputDraft.search("私人备注", library: library.store, offset: 0)
        #expect(hits.isEmpty)
        let preview = try host.store.reviewImport(ControlBundle.study().encoded(as: .json), as: .json)
        let saved = try await host.store.install(preview)
        let pending = try await host.scheduler.request(workflow: saved.workflows[0], inputs: pins)
        let ticket = try await host.scheduler.preview(pending.ref)
        host.submit(ticket, approval: ControlApproval(read: true, write: true, tools: ticket.requiredTools))
        host.detach(window: first)
        await host.show(window: next)
        try await wait { host.runs.first?.value.pendingApproval != nil && host.active.isEmpty }
        let paused = try #require(host.runs.first)
        #expect(paused.value.spend.toolCalls == 1)
        #expect(host.agents.count == 3 && host.workflows.count == 1)
        #expect(host.issue == nil)
        let review = try await host.scheduler.preview(paused.ref)
        #expect(review.requiredTools.isEmpty && review.offeredTools.isEmpty)
        host.submit(review, approval: ControlApproval(read: true, write: true, gate: review.gate?.id))
        try await wait { host.runs.first?.value.state == .completed && host.active.isEmpty }
        let done = try #require(host.runs.first)
        // The finder reads run metadata only, never the underlying text or evidence identifiers.
        let rows = [done, paused]
        let findTool = ControlRunFilter(text: "  LIFEOS_SEARCH  ", state: .completed)
        let hit = try #require(try findTool.apply(to: rows).first)
        #expect(hit.id == done.id && hit.matchedField == "lifeos_search" && hit.state == .completed)
        let operation = try #require(done.value.receipts.first)
        let lookup = ControlRunFilter(text: operation.id.uuidString.lowercased(), state: .awaitingApproval)
        let earlier = try lookup.apply(to: rows)
        #expect(earlier.count == 1 && earlier.first?.state == .awaitingApproval)
        #expect(try ControlRunFilter(text: "  ").apply(to: rows).count == 2)
        #expect(try ControlRunFilter(text: "先试两周").apply(to: rows).isEmpty)
        #expect(try ControlRunFilter(text: pins[0].object.uuidString).apply(to: rows).isEmpty)
        #expect(try ControlRunFilter(text: done.id.uuidString, state: .failed).apply(to: rows).isEmpty)
        let step = try #require(done.value.steps.last)
        #expect(try ControlRunFilter(text: step.name).apply(to: rows).count == 2)
        let export = try await host.store.bundle(for: done.ref, includeOutputs: true)
        #expect(export.artifacts.count == 7)
        #expect(try ControlBundle.decode(export.encoded(as: .zip), as: .zip) == export)
        #expect(host.issue == nil)
        #expect(try await library.store.check().issueCount == 0)
        await host.shutdown()
    }

    @Test func lastWindowAndImmediateReopenDrainThePreviousSessionBeforeAcceptingWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Windows-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = LibraryShelf(root: root)
        let library = try await shelf.create(name: "Synthetic", sample: true)
        let host = library.control
        let first = UUID(), other = UUID(), replacement = UUID()
        host.attach(window: first, to: library)
        host.attach(window: other, to: library)
        let pins = try await ControlInputDraft.example(in: library.store)
        let flow = try await host.store.save(WorkflowDefinition(name: "Join", nodes: [WorkflowNode(name: "Map", kind: .map)]))
        let rule = try await host.schedules.register(ControlSchedule(name: "Once", workflow: flow.ref,
                                                     inputs: pins, trigger: .once(atMS: 4_102_444_800_000)))
        let grant = ControlApproval(read: true, write: true)
        let preview = try await host.schedules.localPreview(rule.ref)
        try await host.schedules.armLocal(preview, approval: grant, repetitions: 1, validFor: 120)
        let run = try await host.scheduler.request(workflow: flow.ref, inputs: pins)
        let early = try await host.scheduler.preview(run.ref)
        let original = host.permissionEpoch
        let resources = host.resources.knowledgeEpoch
        host.detach(window: first)
        #expect(host.permissionEpoch == original && host.resources.knowledgeEpoch == resources)
        #expect(await host.schedules.armedIDs == [rule.id])
        host.detach(window: other)
        host.attach(window: replacement, to: library)
        host.detach(window: other) // late duplicate notification from the previous window
        #expect(host.suspended)
        #expect(host.permissionEpoch != original && host.resources.knowledgeEpoch != resources)
        await host.show(window: replacement)
        #expect(!host.suspended)
        #expect(host.automatic.isEmpty && host.armed.isEmpty && host.active.isEmpty)
        await #expect(throws: ControlFailure.stalePreview) {
            try await host.scheduler.start(early, approval: grant)
        }
        let fresh = try await host.scheduler.preview(run.ref)
        host.submit(fresh, approval: grant)
        try await wait { host.runs.first?.value.state == .completed && host.active.isEmpty }
        await host.shutdown()
        await host.didWake()
        host.attach(window: UUID(), to: library)
        #expect(host.suspended)
        #expect(try await library.store.check().issueCount == 0)
    }

    @Test func sleepClearsAutomaticExecutionAndReconnectionOnlyQueuesOneRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Schedule-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = LibraryShelf(root: root)
        let library = try await shelf.create(name: "Synthetic", sample: true)
        let host = library.control
        let pins = try await ControlInputDraft.example(in: library.store)
        let flow = try await host.store.save(WorkflowDefinition(name: "Join", nodes: [WorkflowNode(name: "Map", kind: .map)]))
        let clock = try await host.schedules.register(ControlSchedule(name: "Later", workflow: flow.ref,
                                                     inputs: pins, trigger: .once(atMS: 4_102_444_800_000)))
        let rule = try await host.schedules.register(ControlSchedule(name: "After network", workflow: flow.ref,
                                                     inputs: pins, trigger: .networkRestored))
        let grant = ControlApproval(read: true, write: true)
        let initial = try await host.schedules.localPreview(clock.ref)
        let separate = try await host.schedules.localPreview(clock.ref)
        try await host.schedules.armLocal(initial, approval: grant, repetitions: 2, validFor: 120)
        try await host.schedules.arm(rule.ref)
        await host.refresh()
        #expect(host.automatic[clock.id]?.remaining == 2)
        await host.willSleep()
        host.network(false)
        host.network(true)
        host.network(true)
        #expect(try await host.store.runs().isEmpty)
        await host.didWake()
        #expect(host.automatic.isEmpty)
        await host.schedules.disarm(clock.id)
        await #expect(throws: ControlFailure.approvalRequired) {
            try await host.schedules.armLocal(separate, approval: grant, repetitions: 1, validFor: 80)
        }
        await host.refresh()
        try await wait { host.runs.count == 1 }
        host.network(true)
        host.network(false)
        host.network(true)
        host.network(true)
        try await wait { host.runs.count == 1 }
        #expect(host.runs[0].value.state == .awaitingApproval)
        #expect(host.runs[0].value.approvalID == nil)
        #expect(host.runs[0].value.outputs.isEmpty)
        await host.shutdown()
        #expect(await host.schedules.armedIDs.isEmpty)
        #expect(try await host.store.runs().count == 1)
    }
}

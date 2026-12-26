import Dispatch
import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Suite("Group review in a Mac workspace")
struct BatchSessionTests {
    private struct Fixture {
        let root: URL
        let shelf: LibraryShelf
        let session: OpenLibrary
        let audio: Record
        let second: Reference
        let page: Reference
        let claim: Reference
        let privateNote: Reference
        var refs: [Reference] { [second, page, claim] }
        func close() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Group-" + UUID().uuidString)
        let shelf = LibraryShelf(root: root)
        let session = try await shelf.create(name: "Batch sample", sample: true)
        let records = try await session.store.list()
        let audio = try #require(records.first { $0.kind == "audio" })
        let pdf = try #require(records.first { $0.kind == "pdf" })
        let claim = try #require(records.first { $0.kind == "claim" })
        let privateNote = try #require(records.first { $0.space == .restricted })
        return Fixture(root: root, shelf: shelf, session: session, audio: audio,
                       second: audio.ref(audio.content.fragments[1].id), page: pdf.ref(pdf.content.fragments[0].id),
                       claim: claim.ref, privateNote: privateNote.ref)
    }

    @Test func perWorkerApprovalAndOpeningStoredReports() async throws {
        let f = try await fixture()
        defer { f.close() }
        let model = BatchSession()
        try await model.load(f.refs + [f.privateNote], in: f.session)
        #expect(model.phase == .editing)
        #expect(model.omitted == 1)
        #expect(model.items.map(\.id) == f.refs)
        #expect(model.items.first?.label.contains("1:15") == true)
        #expect(model.items.first?.excerpt.text == "先试两周")
        #expect(model.assignments[0].included == [f.second, f.claim])
        #expect(model.assignments[1].included == [f.page, f.claim])
        model.assignments[1].waitForPrevious = true
        let firstCost = model.inputBytes
        #expect(model.ceiling == firstCost * 2)
        try await model.prepare()
        let ticket = try #require(model.ticket)
        #expect(ticket.parallelism == 2)
        #expect(ticket.steps.map(\.step.inputs) == [[f.second, f.claim], [f.page, f.claim]])
        #expect(ticket.steps[1].step.after == [ticket.steps[0].step.id])
        #expect(f.session.liveRuns.count == 3)
        #expect(try await f.session.store.list(kind: "artifact").isEmpty)
        await #expect(throws: ReviewError.approvalRequired) {
            try await model.approve(read: true, draft: false, restored: false)
        }
        #expect(model.phase == .awaiting)
        try await model.approve(read: true, draft: true, restored: false)
        #expect(model.phase == .results)
        #expect(model.state == .completed)
        #expect(model.remaining == firstCost)
        #expect(model.items.isEmpty)
        #expect(f.session.liveRuns.isEmpty)
        let parent = try #require(model.parent)
        let opened = BatchSession()
        try await opened.load([parent.ref.latest], in: f.session)
        #expect(opened.parent == parent)
        #expect(opened.rows.count == 2)
        #expect(!opened.canRecover && !opened.canRetry)
        for row in opened.rows {
            let child = try #require(opened.children[row.step.id])
            #expect(child.content.fields["send"] == "denied")
            #expect(child.content.fields["externalCalls"] == "0")
            let link = try #require(opened.artifact(for: row))
            let report = try await f.session.store.read(link)
            #expect(report.content.links == row.step.inputs)
            #expect(!report.content.links.contains(f.privateNote))
        }
    }

    @Test func customAssignmentsAndClosingPreviewPersistADenial() async throws {
        let f = try await fixture()
        defer { f.close() }
        let model = BatchSession()
        try await model.load(f.refs, in: f.session)
        model.resize(4)
        model.parallelism = 4
        model.resize(3)
        #expect(model.parallelism == 3)
        model.assignments[2].included = []
        #expect(!model.canPrepare)
        model.assignments[2].included = [f.page, f.second]
        model.assignments[2].name = model.assignments[1].name
        #expect(!model.canPrepare)
        model.assignments[2].name = "独立复核"
        model.reserveRetry = false
        #expect(model.canPrepare)
        try await model.prepare()
        let ticket = try #require(model.ticket)
        #expect(ticket.steps[2].step.inputs == [f.second, f.page])
        #expect(ticket.maxBytes == ticket.steps.reduce(0) { $0 + $1.step.maxBytes })
        await model.close()
        #expect(model.state == .cancelled)
        #expect(f.session.liveRuns.isEmpty)
        #expect(try await f.session.store.list(kind: "artifact").isEmpty)
        for row in model.rows {
            #expect(model.state(for: row) == .cancelled)
        }
    }

    @Test func restoredCopyNeedsNewApprovalEvenAfterTakingOverInterruptedTasks() async throws {
        let f = try await fixture()
        defer { f.close() }
        let model = BatchSession()
        try await model.load(f.refs, in: f.session)
        try await model.prepare()
        let previous = try #require(model.ticket)
        let parent = Reference(library: f.session.store.id, object: previous.id)
        let otherWindow = BatchSession()
        try await otherWindow.load([parent], in: f.session)
        #expect(!otherWindow.canRecover)
        let directory = f.root.appendingPathComponent("SyntheticArchive")
        try await f.session.store.export(to: directory)
        let copy = try await f.shelf.create(name: "Clean copy", restoring: directory)
        #expect(copy.store.isRecovered)
        let restarted = BatchSession()
        try await restarted.load([parent], in: copy)
        #expect(restarted.canRecover)
        try await restarted.recover()
        #expect(restarted.state == .paused)
        try await restarted.retry()
        #expect(restarted.ticket?.id != previous.id)
        #expect(restarted.phase == .awaiting)
        await #expect(throws: ReviewError.approvalRequired) {
            try await restarted.approve(read: true, draft: true, restored: false)
        }
        #expect(try await copy.store.list(kind: "artifact").isEmpty)
        try await restarted.approve(read: true, draft: true, restored: true)
        #expect(restarted.state == .completed)
        #expect(try await copy.store.list(kind: "artifact").count == 2)
        #expect(try await f.session.store.list(kind: "artifact").isEmpty)
        try await model.decline()
    }

    @Test func withdrawalPreventsApprovalAndSuccessfulWorkersAreNeverRetried() async throws {
        let f = try await fixture()
        defer { f.close() }
        let model = BatchSession()
        try await model.load(f.refs, in: f.session)
        try await model.prepare()
        var content = f.audio.content
        content.fields["memory"] = "excluded"
        let blocked = try await f.session.store.commit([
            .revise(base: f.audio.ref, content: content)
        ], reason: "Exclude audio")[0]
        try await model.approve(read: true, draft: true, restored: false)
        #expect(model.state == .partial)
        #expect(model.rows.map(\.state) == [.failed, .completed])
        #expect(model.canRetry)
        await #expect(throws: ReviewError.inaccessible) { try await model.retry() }
        #expect(model.phase == .results)
        try await f.session.store.commit([
            .revise(base: blocked.ref, content: f.audio.content)
        ], reason: "Explicitly re-enable")
        try await model.retry()
        #expect(model.ticket?.steps.count == 1)
        #expect(model.ticket?.steps.first?.step.inputs == [f.second, f.claim])
        #expect(model.items.map(\.id) == [f.second, f.claim])
        try await model.approve(read: true, draft: true, restored: false)
        #expect(model.state == .completed)
        #expect(try await f.session.store.list(kind: "artifact").count == 2)
    }

    @Test func pauseOrCancelWhileAWriterHoldsTheLibrary() async throws {
        for pause in [true, false] {
            let f = try await fixture()
            defer { f.close() }
            let model = BatchSession()
            try await model.load(f.refs, in: f.session)
            model.parallelism = 1
            try await model.prepare()
            let store = f.session.store
            let release = DispatchSemaphore(value: 0)
            let (held, signal) = AsyncStream<Void>.makeStream()
            let writer = Task.detached {
                try await store.commit([.create(kind: "note", content: Content(title: "Synthetic writer"))],
                    reason: "Hold for cancellation", beforeCommit: {
                        signal.yield(())
                        _ = release.wait(timeout: .now() + 5)
                    })
            }
            for await _ in held { break }
            let execution = Task { try await model.approve(read: true, draft: true, restored: false) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while model.phase == .awaiting && .now < deadline { await Task.yield() }
            try #require(model.phase == .running)
            try await Task.sleep(for: .milliseconds(20))
            let stop = Task { try await model.stop(pause: pause) }
            while model.phase == .running && .now < deadline { await Task.yield() }
            release.signal()
            _ = try await writer.value
            try await stop.value
            try await execution.value
            #expect(model.state == (pause ? .paused : .cancelled))
            #expect(model.canRetry == pause)
            #expect(f.session.liveRuns.isEmpty)
            #expect(try await store.list(kind: "artifact").isEmpty)
            if pause {
                try await model.retry()
                #expect(model.phase == .awaiting)
                try await model.approve(read: true, draft: true, restored: false)
                #expect(model.state == .completed)
            }
        }
    }
}

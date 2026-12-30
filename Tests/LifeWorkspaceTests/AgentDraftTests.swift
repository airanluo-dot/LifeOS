import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@Suite("Agent editing, projections and destination changes")
struct AgentDraftTests {
    private var agent: AgentDefinition {
        AgentDefinition(name: "Synthetic reader", role: "Read Chinese", task: "Compare evidence")
    }

    @Test func jsonFieldNamesAreValidatedAndClearedOnFormatChange() throws {
        var draft = AgentDraft(agent)
        draft.choose(.apple)
        draft.chooseOutput(.json)
        draft.jsonKeyList = "excerpt， category"
        #expect(draft.value.jsonKeys == ["excerpt", "category"])
        #expect(draft.issue(library: UUID(), tools: []) == nil)
        draft.jsonKeyList = "excerpt,excerpt"
        #expect(draft.issue(library: UUID(), tools: []) == .jsonKeys)
        draft.jsonKeyList = "excerpt,"
        #expect(draft.issue(library: UUID(), tools: []) == .jsonKeys)
        draft.chooseOutput(.markdown)
        #expect(draft.value.jsonKeys == nil)
        draft.chooseOutput(.json)
        draft.jsonKeyList = "excerpt"
        draft.choose(.source)
        #expect(draft.value.outputFormat == nil && draft.jsonKeyList.isEmpty)
    }

    @Test func switchingIsExplicitAndResetsConnectionPermissionsAndPricing() throws {
        let libraryID = UUID()
        var draft = AgentDraft(agent)
        let id = draft.value.id
        draft.choose(.lmStudio)
        #expect(draft.issue(library: libraryID, tools: []) == .model)
        draft.chooseModel("pinned")
        #expect(draft.issue(library: libraryID, tools: []) == .connection)
        draft.connectionAllowed = true
        #expect(draft.issue(library: libraryID, tools: []) == nil)
        #expect(draft.value.environment.allowLoopback)
        #expect(!draft.value.environment.allowRemote)
        draft.choose(.compatible)
        draft.changeEndpoint("http://remote.example/v1")
        draft.connectionAllowed = true
        #expect(!draft.connectionAllowed)
        #expect(draft.issue(library: libraryID, tools: []) == .endpoint)
        draft.changeEndpoint("https://remote.example/v1/")
        draft.chooseModel("testing")
        draft.connectionAllowed = true
        #expect(draft.value.environment.allowRemote)
        #expect(!draft.value.environment.allowLoopback)
        #expect(try draft.profile.serviceURL(chat: false).absoluteString == "https://remote.example/v1/models")
        draft.set("1.5", for: .inputPrice)
        #expect(draft.issue(library: libraryID, tools: []) == .prices)
        draft.set("5", for: .outputPrice)
        #expect(draft.issue(library: libraryID, tools: []) == nil)
        draft.value.profile.qwenNoThink = true
        draft.chooseModel("different")
        #expect(draft.profile.qwenNoThink == nil)
        #expect(draft.profile.inputUSDPerMillion == nil && draft.profile.outputUSDPerMillion == nil)
        draft.changeEndpoint("https://new.example/v1")
        #expect(!draft.connectionAllowed && draft.profile.model.isEmpty)
        draft.choose(.lmStudio)
        #expect(!draft.connectionAllowed && draft.profile.model == "pinned")
        draft.choose(.apple)
        #expect(draft.profile.model == "default")
        #expect(draft.value.id == id)
        #expect(draft.value.copy(named: "Copy").id != id)
    }

    @Test func invalidLimitsAndUnavailableToolsCannotBeSavedSilently() throws {
        let id = UUID()
        var draft = AgentDraft(agent)
        draft.value.tools = ["lifeos_read"]
        #expect(draft.issue(library: id, tools: []) == .tools)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == nil)
        draft.choose(.apple)
        draft.set("", for: .context)
        #expect(draft.text(.context).isEmpty)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == .context)
        draft.set("1024", for: .context)
        draft.set("1024", for: .output)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == .context)
        draft.set("256", for: .output)
        draft.set("1s", for: .timeout)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == .timeout)
        draft.set("10", for: .timeout)
        draft.set("131073", for: .bytes)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == .bytes)
        draft.set("4096", for: .bytes)
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == nil)
        draft.value.environment.spaces = []
        #expect(draft.issue(library: id, tools: ToolRegistry.builtins) == .scope)
    }

    @Test func pinsRetainHistoricalFragmentsAndHonorSubsequentExclusion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Editor-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = try Library(at: dir.appendingPathComponent("example.sqlite"))
        let records = try await SampleLibrary.populate(library)
        let recording = try #require(records.first { $0.kind == "audio" })
        let privateNote = try #require(records.first { $0.space == .restricted })
        let clip = try #require(recording.content.fragments.first {
            if case let .media(start, end, _) = $0.anchor { return start == 75_000 && end == 80_000 }
            return false
        })
        let pin = recording.ref(clip.id)
        var draft = AgentDraft(agent)
        let spaces = draft.value.environment.spaces
        let page = try await AgentPinCandidate.page(query: "先试两周", library: library, spaces: spaces, offset: 0)
        #expect(page.rows.contains { $0.id == pin && $0.details.contains("1:15") })
        let newest = pin.latest.url.absoluteString
        await #expect(throws: AgentDraft.Issue.scope) {
            try await AgentPinCandidate.page(query: newest, library: library, spaces: spaces, offset: 0)
        }
        await #expect(throws: (any Error).self) {
            try await AgentPinCandidate.resolve(privateNote.ref, library: library, spaces: spaces)
        }
        #expect(throws: AgentDraft.Issue.scope) { try draft.add(pin.latest, library: library.id, remember: true) }
        #expect(throws: AgentDraft.Issue.scope) { try draft.add(pin, library: UUID(), remember: true) }
        try draft.add(pin, library: library.id, remember: true)
        draft.limitSelection(true)
        #expect(draft.value.allowed == [pin])
        #expect(draft.value.memory == [pin])
        draft.remember(pin, enabled: false)
        #expect(draft.value.allowed == [pin] && draft.value.memory.isEmpty)
        var edited = recording.content
        edited.fragments.removeAll { $0.id == clip.id }
        let revised = try await library.commit([.revise(base: recording.ref, content: edited)], reason: "Revision")[0]
        let historical = try await AgentPinCandidate.page(query: pin.url.absoluteString,
                                                         library: library, spaces: spaces, offset: 0)
        let exact = try #require(historical.rows.first)
        #expect(exact.id == pin && exact.historical && exact.text == clip.quote)
        edited.fields["memory"] = "excluded"
        try await library.commit([.revise(base: revised.ref, content: edited)], reason: "Exclusion")
        await #expect(throws: (any Error).self) {
            try await AgentPinCandidate.resolve(pin, library: library, spaces: spaces)
        }
        draft.remove(pin)
        #expect(draft.value.allowed == [] && draft.value.memory.isEmpty)
    }
}

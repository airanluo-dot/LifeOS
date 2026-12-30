import Foundation
import LifeCore
import Synchronization
import Testing
@testable import LifeAgent

/// A real system model is required. Never substitute a network service or a canned result.
/// This entry point creates a temporary synthetic library and accepts no library path.
@Suite("Apple Foundation Models, opt-in synthetic round trip")
struct ProviderAppleLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIFEOS_TEST_APPLE_GATEWAY"] == "1"
                      && AppleAgentModel.available,
                   "Requires explicit opt-in and the on-device Apple Intelligence model"))
    func deviceReportToolsAndStandaloneDocuments() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Device-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try Library(at: directory.appendingPathComponent("synthetic.sqlite"))
        let fact = "The trial lasts 14 days."
        let title = "Internal synthetic label"
        let records = try await library.commit([
            .create(kind: "note", content: Content(title: title, text: fact))
        ], reason: "Synthetic on-device fixture")
        let source = try #require(records.first).ref
        let excerpt = try await library.excerpt(source, as: .selection([source]))
        let input = ReviewInput(index: 1, kind: excerpt.kind, text: excerpt.text)
        let profile = ModelProfile(provider: .apple, maxOutputTokens: 512)
        let gateway = ModelGateway()
        let models = try await gateway.discover(profile: profile) { throw ReviewError.sendingDisabled }
        try #require(models == ["default"])

        func infer(_ request: ModelRequest) async throws -> ModelReply {
            let prepared = try gateway.prepare(profile: profile, request: request)
            let payload = String(decoding: prepared.payload, as: UTF8.self)
            try #require(!payload.contains(title) && !payload.contains("lifeos://"))
            let fragments = Mutex("")
            let reply = try await gateway.perform(prepared) {
                guard prepared.profile.provider == .apple, prepared.destination == nil,
                      !prepared.profile.usesNetwork, request.inputs.isEmpty || request.inputs == [input]
                else { throw ReviewError.sendingDisabled }
            } stream: { part in fragments.withLock { $0 += part } }
            #expect(reply.usage.costUSD == 0 && !reply.usage.estimated)
            #expect(reply.usage.inputTokens > 0 && reply.usage.outputTokens > 0)
            if reply.toolCalls.isEmpty { #expect(!fragments.withLock { $0 }.isEmpty) }
            print("Device \(request.format.rawValue), tools \(reply.toolCalls.count), tokens \(reply.usage.inputTokens) + \(reply.usage.outputTokens)")
            return reply
        }

        let role = "Review the duration of a synthetic trial."
        let registry = ToolRegistry(library: library)
        let session = try await registry.open(inputs: [source], tools: ["lifeos_read"], maxCalls: 1)
        let result: ToolResult
        do {
            let task = "First propose the lifeos_read tool for source number 1. Set index to 1. Leave findings empty."
            let proposal = try await infer(.init(role: role, task: task, inputs: [input],
                                                 tools: session.definitions.map(\.modelTool)))
            try #require(proposal.toolCalls.count == 1 && proposal.findings.isEmpty && proposal.document == nil)
            let call = proposal.toolCalls[0]
            try #require(call.name == "lifeos_read")
            result = try await session.invoke(name: call.name, arguments: call.arguments)
            await session.revoke()
        } catch {
            await session.revoke()
            throw error
        }
        try #require(result.references == [source] && result.text.contains(fact))
        let report = try await infer(.init(role: role, task: "State the trial duration in digits and cite the source.",
                                            inputs: [input], toolResults: [result.text]))
        let finding = try #require(report.findings.first)
        #expect(finding.statement.contains("14") && finding.citations == [1])
        #expect(report.document == nil && report.toolCalls.isEmpty)

        let markdown = try await infer(.init(role: "Write a project plan.", task: "Write a Markdown heading for a trial.",
                                              inputs: [], format: .markdown))
        let heading = try #require(markdown.document)
        #expect(heading.contains("#") && markdown.findings.isEmpty)
        let json = try await infer(.init(role: "Prepare structured trial settings.",
                                         task: "Return one JSON object containing the integer field days with value 14.",
                                         inputs: [], format: .json))
        let document = try #require(json.document)
        let fields = try ProviderPrompt.checked(Data(document.utf8))
        #expect(MCPFrame.integer(fields["days"]) == 14 && json.findings.isEmpty)
    }
}

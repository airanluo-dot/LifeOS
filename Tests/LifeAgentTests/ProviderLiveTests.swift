import Foundation
import LifeCore
import Synchronization
import Testing
@testable import LifeAgent

/// Opt-in only. The endpoint, model alias, fixture, grant and public task are fixed.
// The test process never launches the inference server or accepts a path to a user's library.
@Suite("Real local model and scoped MCP, synthetic input only")
struct ProviderLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIFEOS_TEST_MODEL_GATEWAY"] == "1"))
    func localToolRoundTrip() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Gateway-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let library = try Library(at: url.appendingPathComponent("synthetic.sqlite"))
        let records = try await SampleLibrary.populate(library)
        let recording = try #require(records.first { $0.kind == "audio" })
        let clip = try #require(recording.content.fragments.first {
            if case let .media(start, end, _) = $0.anchor { return start == 75_000 && end == 80_000 }
            return false
        })
        try #require(clip.quote == "先试两周")
        let source = recording.ref(clip.id)
        let input = ReviewInput(index: 1, kind: "audio", text: clip.quote)
        let registry = ToolRegistry(library: library)
        let session = try await registry.open(inputs: [source], tools: ["lifeos_read"], maxCalls: 1)
        let gateway = ModelGateway()
        let profile = ModelProfile(provider: .lmStudio, endpoint: "http://127.0.0.1:1235/v1",
                                   model: "lifeos-qwen3-4b", maxOutputTokens: 384,
                                   timeoutSeconds: 600, responseFormat: .prompt)
        let models = try await gateway.discover(profile: profile) {
            guard !profile.isRemote else { throw ReviewError.sendingDisabled }
        }
        try #require(models.contains(profile.model))
        let fragments = Mutex("")
        let role = "你是负责核对试行期限的中文证据审查员。"
        let task = """
            如果 previousResults 为空，先调用一次 lifeos_read 工具，参数 index 为 1，等待读取结果。
            否则只用 JSON 输出一条发现，注明试行期限，引用资料 1。不要输出其他文字。
            """
        func send(_ request: ModelRequest) async throws -> ModelReply {
            let prepared = try gateway.prepare(profile: profile, request: request)
            let body = String(decoding: prepared.payload, as: UTF8.self)
            try #require(!body.contains("lifeos://") && !body.contains(recording.content.title))
            return try await gateway.perform(prepared) {
                guard prepared.destination?.absoluteString == "http://127.0.0.1:1235/v1/chat/completions",
                      request.inputs == [input], request.role == role, request.task == task
                else { throw ReviewError.sendingDisabled }
            } stream: { text in
                fragments.withLock { $0 += text }
            }
        }
        let proposal = try await send(ModelRequest(role: role, task: task, inputs: [input],
                                                   tools: session.definitions.map(\.modelTool)))
        try #require(proposal.toolCalls.count == 1 && proposal.findings.isEmpty)
        let call = proposal.toolCalls[0]
        try #require(call.name == "lifeos_read")
        let result = try await session.invoke(name: call.name, arguments: call.arguments)
        await session.revoke()
        try #require(result.references == [source] && result.text.contains(clip.quote))
        let reply = try await send(ModelRequest(role: role, task: task, inputs: [input], toolResults: [result.text]))
        let finding = try #require(reply.findings.first)
        #expect(reply.toolCalls.isEmpty)
        #expect(finding.statement.contains("两周") && finding.citations == [1])
        #expect(fragments.withLock { $0 }.contains(finding.statement))
        #expect(proposal.receipt != reply.receipt)
        #expect(!proposal.usage.estimated && !reply.usage.estimated)
        print("Synthetic model \(profile.model) / \(call.name) \(String(decoding: call.arguments, as: UTF8.self))")
        print("Tool request tokens \(proposal.usage.inputTokens) + \(proposal.usage.outputTokens)")
        print("Report tokens \(reply.usage.inputTokens) + \(reply.usage.outputTokens)")
        print("Synthetic finding \(finding.statement) \(finding.citations)")
    }
}

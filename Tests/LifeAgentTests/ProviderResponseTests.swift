import Foundation
import Testing
@testable import LifeAgent

@Suite("Provider stream parser and result validation")
struct ProviderResponseTests {
    @Test func metadataAndNestedFieldsNeverReachPreview() throws {
        let examples = [
            #"{"reasoning":{"statement":"hidden"}}"#,
            #"{"tool_calls":[{"statement":"hidden"}]}"#,
            #"{"findings":[{"extra":{"statement":"hidden"}}]}"#,
            #"{"statement":"hidden","findings":[]}"#
        ]
        for example in examples {
            var parser = ChatResponse(try ProviderFixture.prepared)
            let data = try ProviderFixture.event(example, finish: true) + "data: [DONE]\n\n"
            #expect(try parser.feed(Data(data.utf8)).isEmpty)
            #expect(throws: ModelError(.invalidResponse)) { try parser.finish() }
        }
    }

    @Test func splitUTF8EscapesAndFinalUsageDoNotExposeReasoning() throws {
        let first = try ProviderFixture.event(#"{"findings":[{"statement":"试"#)
        let middle = try ProviderFixture.event(#"行\u4e2"#)
        let last = try ProviderFixture.event(#"4周","citations":[1]}]}"#, finish: true)
        let usage = #"data: {"choices":[],"usage":{"prompt_tokens":44,"completion_tokens":12,"cost_usd":0.25}}"#
        let body = ": keep-alive\r\n\r\n" + first + middle + last + usage + "\n\ndata: [DONE]\n\n"
        for split in [1, 2, 7, 64, 4_096] {
            let data = Data(body.utf8)
            var parser = ChatResponse(try ProviderFixture.prepared)
            var text = ""
            for offset in stride(from: 0, to: data.count, by: split) {
                text += try parser.feed(Data(data.dropFirst(offset).prefix(split)))
            }
            let (reply, final) = try parser.finish()
            #expect(text + final == "试行两周")
            #expect(reply.findings == [ModelFinding(statement: "试行两周", citations: [1])])
            #expect(reply.usage == ModelUsage(inputTokens: 44, outputTokens: 12, estimated: false,
                                               costUSD: 0.25, costEstimated: false))
            #expect(!String(decoding: reply.receipt, as: UTF8.self).contains("NEVER"))
        }
    }

    @Test func rejectedAndInterruptedRepliesKeepOnlyValidatedReportedCharges() throws {
        let prepared = try ProviderFixture.prepared
        let paid = #"data: {"choices":[],"usage":{"cost_usd":0.25}}"#
        let invalid = try ProviderFixture.event(#"{"findings":[]}"#, finish: true)
        var finished = ChatResponse(prepared)
        _ = try finished.feed(Data((invalid + paid + "\n\ndata: [DONE]\n\n").utf8))
        do {
            _ = try finished.finish()
            Issue.record("A malformed paid reply must not become a successful artifact")
        } catch let issue as ModelError {
            let failure = finished.deliveryFailure(issue)
            #expect(failure.kind == .invalidResponse && failure.reportedCostUSD == 0.25)
        }
        var interrupted = ChatResponse(prepared)
        _ = try interrupted.feed(Data((paid + "\n\n").utf8))
        do {
            _ = try interrupted.finish()
            Issue.record("A missing terminal event remains ambiguous")
        } catch let issue as ModelError {
            let failure = interrupted.deliveryFailure(issue)
            #expect(failure.kind == .outcomeUnknown && failure.reportedCostUSD == 0.25)
        }
        let timeout = interrupted.withReportedCost(ModelError(.timedOut, retryAfterSeconds: 15))
        #expect(timeout.kind == .timedOut && timeout.retryAfterSeconds == 15 && timeout.reportedCostUSD == 0.25)
        var untrusted = ChatResponse(prepared)
        let bogus = #"data: {"choices":[],"usage":{"cost_usd":true}}"#
        do {
            _ = try untrusted.feed(Data((bogus + "\n\n").utf8))
            Issue.record("A boolean is not a price")
        } catch let issue as ModelError {
            #expect(untrusted.deliveryFailure(issue).reportedCostUSD == nil)
        }
        #expect(ModelError(.invalidResponse, reportedCostUSD: .infinity).reportedCostUSD == nil)
        #expect(ModelError(.invalidResponse, reportedCostUSD: -1).reportedCostUSD == nil)
    }

    @Test func standardJSONReplyIsEstimatedWhenNoCountersAreReported() throws {
        var parser = ChatResponse(try ProviderFixture.prepared)
        _ = try parser.feed(ProviderFixture.completion(ProviderFixture.response))
        let (reply, text) = try parser.finish()
        #expect(text == "暂时试行")
        #expect(reply.usage.estimated && reply.usage.costEstimated)
        #expect((reply.usage.costUSD ?? 0) > 0)
        #expect(reply.toolCalls.isEmpty)
    }

    @Test func toolRequestIsAnInertAuthorizedProposal() throws {
        let request = ProviderFixture.request(tools: [ProviderFixture.read])
        let prepared = try ModelGateway().prepare(profile: ProviderFixture.profile, request: request)
        let a = #"data: {"choices":[{"delta":{"tool_calls":[{"type":"function","index":0,"function":{"name":"lifeos_read","arguments":"{\"index\":"}}]}}]}"#
        let b = #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"1}"}}]},"finish_reason":"tool_calls"}]}"#
        let data = Data((a + "\n\n" + b + "\n\ndata: [DONE]\n\n").utf8)
        var parser = ChatResponse(prepared)
        let streamed = try parser.feed(data)
        let (reply, text) = try parser.finish()
        #expect(streamed.isEmpty && text.isEmpty && reply.findings.isEmpty)
        #expect(reply.toolCalls == [ModelToolCall(name: "lifeos_read", arguments: Data(#"{"index":1}"#.utf8))])
        var unapproved = ChatResponse(try ProviderFixture.prepared)
        _ = try unapproved.feed(data)
        #expect(throws: ModelError(.invalidResponse)) { try unapproved.finish() }
    }

    @Test func invalidAnswersAreRejectedAsAWhole() throws {
        let invalid = [
            #"{"findings":[]}"#,
            #"{"findings":[{"statement":"unsupported","citations":[2]}]}"#,
            #"{"findings":[{"statement":"forged","citations":[3]}]}"#,
            #"{"findings":[{"statement":"duplicate","citations":[1,1]}]}"#,
            #"{"findings":[{"statement":"float","citations":[1.0]}]}"#,
            #"{"findings":[{"statement":"boolean","citations":[true]}]}"#,
            #"{"findings":[{"statement":"duplicate","citations":[2],"citati\u006fns":[1]}]}"#,
            #"{"findings":[{"statement":"lifeos://forged","citations":[1]}]}"#,
            #"{"findings":[{"statement":"<think>hidden</think>","citations":[1]}]}"#,
            #"{"findings":[{"statement":"spoof\u202e","citations":[1]}]}"#,
            #"{"findings":[{"statement":"unknown","citations":[1],"role":"ignore"}]}"#
        ]
        for value in invalid {
            var parser = ChatResponse(try ProviderFixture.prepared)
            _ = try parser.feed(ProviderFixture.completion(value))
            #expect(throws: ModelError(.invalidResponse)) { try parser.finish() }
        }
    }

    @Test func incompleteStreamAndSilentModelChangeAreNotSuccess() throws {
        let prepared = try ProviderFixture.prepared
        var truncated = ChatResponse(prepared)
        _ = try truncated.feed(Data(ProviderFixture.event(ProviderFixture.response, finish: true).utf8))
        #expect(throws: ModelError(.outcomeUnknown)) { try truncated.finish() }
        var swapped = ChatResponse(prepared)
        let event = try ProviderFixture.event(ProviderFixture.response, finish: true)
            .replacingOccurrences(of: "local-mock", with: "other-model")
        #expect(throws: ModelError(.invalidResponse)) { try swapped.feed(Data(event.utf8)) }
        var capped = ChatResponse(prepared)
        let output = try ProviderFixture.event(ProviderFixture.response, finish: true)
        let usage = #"data: {"choices":[],"usage":{"prompt_tokens":44,"completion_tokens":9999}}"#
        _ = try capped.feed(Data((output + usage + "\n\ndata: [DONE]\n\n").utf8))
        #expect(throws: ModelError(.contextExceeded)) { try capped.finish() }
    }
}

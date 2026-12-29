import CoreFoundation
import Foundation
import LifeCore

/// A stream is provisional UI feedback only. Never display raw provider events, tool arguments,
/// reasoning fields or other untrusted metadata. Decode complete UTF-8/JSON escapes across chunks.
private struct PublicStatements {
    private enum Path { case root, findings, finding, statement, other }
    private var path = [Path]()
    private var inString = false
    private var escaped = false
    private var token = ""
    private var key: Path?
    private var awaitingValue: Path?
    private var capturing = false
    private var sent = ""
    private var first = true
    private var stopped = false

    mutating func append(_ delta: String) -> String {
        var emitted = ""
        for scalar in delta.unicodeScalars {
            guard !stopped else { break }
            if inString {
                if !escaped, scalar == "\"" {
                    if capturing { emitted += visibleSuffix() }
                    // Only $.findings[*].statement can be previewed. In particular,
                    // a "statement" field in tool or reasoning metadata stays hidden.
                    if path.last == .root && token == "\"findings" { key = .findings }
                    if path.last == .finding && token == "\"statement" && !capturing { key = .statement }
                    inString = false
                    capturing = false
                } else {
                    token.unicodeScalars.append(scalar)
                    if token.utf8.count > 8_192 { stopped = true }
                    escaped = !escaped && scalar == "\\"
                }
            } else if !scalar.properties.isWhitespace {
                if path.isEmpty && scalar != "{" { stopped = true; break }
                switch scalar {
                case "{":
                    path.append(path.isEmpty ? .root : path.last == .findings ? .finding : .other)
                case "[":
                    path.append(awaitingValue == .findings ? .findings : .other)
                case "}", "]":
                    path.removeLast()
                    if path.isEmpty { stopped = true }
                case "\"":
                    inString = true
                    token = "\""
                    sent = ""
                    capturing = awaitingValue == .statement
                default: break
                }
                if path.count > 16 { stopped = true }
                awaitingValue = scalar == ":" ? key : nil
                key = nil
            }
        }
        if capturing && !escaped && !stopped { emitted += visibleSuffix() }
        return emitted
    }

    private mutating func visibleSuffix() -> String {
        guard let value = try? JSONDecoder().decode(String.self, from: Data((token + "\"").utf8)),
              value.utf8.count <= 1_024, value.utf8.starts(with: sent.utf8),
              value.utf8.count > sent.utf8.count, value.rangeOfCharacter(from: .controlCharacters) == nil,
              !["<", ">", "[", "]", "://"].contains(where: value.contains),
              !value.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return "" }
        let prefix = sent.isEmpty && !first ? "\n" : ""
        let suffix = String(decoding: value.utf8.dropFirst(sent.utf8.count), as: UTF8.self)
        first = false
        sent = value
        return prefix + suffix
    }
}

/// Validates both native structured generation and OpenAI-compatible responses.
enum ProviderAnswer {
    static func validate(_ prepared: PreparedModelRequest, findings: [ModelFinding], calls: [ModelToolCall],
                         measured: (Int, Int)?, outputBytes: Int, reportedUSD: Double? = nil,
                         response: Data) throws -> ModelReply {
        let problem = ModelError(.invalidResponse)
        guard findings.isEmpty != calls.isEmpty, calls.count <= 8 else { throw problem }
        if !calls.isEmpty {
            for call in calls {
                guard prepared.request.tools.contains(where: { $0.name == call.name }),
                      call.arguments.count <= 32_768,
                      (try? ProviderPrompt.checked(call.arguments)) != nil
                else { throw problem }
            }
        } else {
            do { try ReviewPrompt.validate(findings, inputs: prepared.request.inputs) }
            catch { throw problem }
            guard !findings.contains(where: {
                $0.statement.unicodeScalars.contains(where: { $0.properties.isBidiControl })
            }) else { throw problem }
        }
        let profile = prepared.profile
        // If a provider omits usage, make that visible. The reservation remains the conservative
        // upper bound; this estimate is never used to authorize another request.
        let input = measured?.0 ?? (prepared.payload.count + 2) / 3
        let output = measured?.1 ?? min(profile.maxOutputTokens, (outputBytes + 2) / 3)
        guard (0...prepared.maximumInputTokens).contains(input), (0...profile.maxOutputTokens).contains(output)
        else { throw ModelError(.contextExceeded) }
        let cost = reportedUSD ?? profile.cost(input: input, output: output)
        let usage = ModelUsage(inputTokens: input, outputTokens: output, estimated: measured == nil,
                               costUSD: cost, costEstimated: reportedUSD == nil && profile.usesNetwork && cost != nil)
        let receipt = try ProviderPrompt.json([
            "operation": prepared.id.uuidString, "request": digest(prepared.payload), "response": digest(response)
        ])
        return ModelReply(findings: findings, toolCalls: calls, usage: usage, receipt: receipt)
    }
}

/// A bounded parser for line-delimited SSE (CR/LF, comments, multiline data) and nonstreaming JSON.
/// All shards are accumulated for exactly one choice. An interrupted or truncated stream is not success.
struct ChatResponse: Sendable {
    typealias Fields = ProviderPrompt.Fields
    private struct Proposal: Sendable {
        var name = ""
        var arguments = ""
    }
    private let prepared: PreparedModelRequest
    private var raw = Data()
    private var plain: Bool?
    private var skipLF = false
    private var line = Data()
    private var event = Data()
    private var done = false
    private var completion: String?
    private var content = ""
    private var partial = PublicStatements()
    private var calls: [Int: Proposal] = [:]
    private var measured: (Int, Int)?
    private var reportedUSD: Double?
    private let bad = ModelError(.invalidResponse)

    init(_ prepared: PreparedModelRequest) { self.prepared = prepared }

    mutating func feed(_ chunk: Data) throws -> String {
        guard chunk.count <= 2_097_152 - raw.count else { throw ModelError(.tooLarge) }
        raw.append(chunk)
        if plain == nil, let byte = chunk.first(where: { ![9, 10, 13, 32].contains($0) }) {
            plain = byte == 123
        }
        guard plain == false else { return "" }
        var emitted = ""
        for byte in chunk {
            if skipLF && byte == 10 { skipLF = false; continue }
            skipLF = byte == 13
            if byte == 10 || byte == 13 {
                emitted += try consumeLine()
                line.removeAll(keepingCapacity: true)
            } else {
                guard line.count < 262_144 else { throw ModelError(.tooLarge) }
                line.append(byte)
            }
        }
        return emitted
    }

    private mutating func consumeLine() throws -> String {
        if line.isEmpty {
            guard !event.isEmpty else { return "" }
            defer { event.removeAll(keepingCapacity: true) }
            guard !done else { throw bad }
            if event == Data("[DONE]".utf8) { done = true; return "" }
            return try parse(event, streaming: true)
        }
        let prefix = "data:".utf8
        if line.starts(with: prefix) {
            if !event.isEmpty { event.append(10) }
            let tail = line.dropFirst(prefix.count)
            event.append(tail.first == 32 ? tail.dropFirst() : tail)
            guard event.count <= 262_144 else { throw ModelError(.tooLarge) }
        }
        return ""
    }

    private mutating func parse(_ data: Data, streaming: Bool) throws -> String {
        let fields = try ProviderPrompt.checked(data, maxBytes: 262_144)
        guard fields["error"] == nil, let choices = fields["choices"] as? [Fields], choices.count <= 1 else { throw bad }
        if let model = fields["model"] as? String, !model.isEmpty, model != prepared.profile.model {
            // The endpoint must not silently substitute another model.
            throw bad
        }
        if let usage = fields["usage"] as? Fields { try readUsage(usage) }
        guard let choice = choices.first else { return "" }
        guard completion == nil, choice["index"] == nil || MCPFrame.integer(choice["index"]) == 0,
              let message = choice[streaming ? "delta" : "message"] as? Fields,
              message["refusal"] == nil || message["refusal"] is NSNull,
              message["role"] == nil || message["role"] as? String == "assistant"
        else { throw bad }
        if let finish = choice["finish_reason"] as? String {
            if finish == "length" { throw ModelError(.contextExceeded) }
            guard ["stop", "tool_calls"].contains(finish) else { throw bad }
            completion = finish
        }
        if let proposals = message["tool_calls"] as? [Fields] {
            guard proposals.count <= 8 else { throw bad }
            for (position, entry) in proposals.enumerated() {
                let ordinal = MCPFrame.integer(entry["index"]) ?? (streaming ? -1 : position)
                guard (0..<8).contains(ordinal), let function = entry["function"] as? Fields,
                      entry["type"] == nil || entry["type"] as? String == "function" else { throw bad }
                var item = calls[ordinal] ?? Proposal()
                if let name = function["name"] as? String { item.name += name }
                if let arguments = function["arguments"] as? String { item.arguments += arguments }
                guard item.name.utf8.count <= 64, item.arguments.utf8.count <= 32_768 else { throw bad }
                calls[ordinal] = item
            }
        }
        guard let delta = message["content"] as? String else { return "" }
        guard delta.utf8.count <= 131_072 - content.utf8.count else { throw ModelError(.tooLarge) }
        content += delta
        return partial.append(delta)
    }

    private mutating func readUsage(_ fields: Fields) throws {
        if fields["prompt_tokens"] != nil || fields["completion_tokens"] != nil {
            guard let input = MCPFrame.integer(fields["prompt_tokens"]),
                  let output = MCPFrame.integer(fields["completion_tokens"]), input >= 0, output >= 0 else { throw bad }
            measured = (input, output)
        }
        if let cost = fields["cost_usd"] {
            guard let number = cost as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1_000_000).contains(number.doubleValue) else { throw bad }
            reportedUSD = number.doubleValue
        }
    }

    mutating func finish() throws -> (ModelReply, String) {
        var text = ""
        if plain == true {
            text = try parse(raw, streaming: false)
        } else {
            if !line.isEmpty {
                text += try consumeLine()
                line.removeAll()
            }
            text += try consumeLine()
            guard done else { throw ModelError(.outcomeUnknown) }
        }
        let proposals = try calls.keys.sorted().enumerated().map { i, key -> ModelToolCall in
            guard i == key, let proposal = calls[key] else { throw bad }
            return ModelToolCall(name: proposal.name, arguments: Data(proposal.arguments.utf8))
        }
        var findings = [ModelFinding]()
        if proposals.isEmpty {
            guard completion == "stop" else { throw bad }
            let result = try ProviderPrompt.checked(Data(content.utf8), maxBytes: 131_072)
            guard result.count == 1, let entries = result["findings"] as? [Fields], entries.count <= 32
            else { throw bad }
            findings = try entries.map { entry in
                guard entry.count == 2, let statement = entry["statement"] as? String,
                      let sources = entry["citations"] as? [Any], sources.count <= 64 else { throw bad }
                let numbers = sources.compactMap(MCPFrame.integer)
                guard numbers.count == sources.count else { throw bad }
                return ModelFinding(statement: statement, citations: numbers)
            }
        } else {
            guard completion == "tool_calls", content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw bad }
        }
        let size = content.utf8.count + proposals.reduce(0) { $0 + $1.name.utf8.count + $1.arguments.count }
        let reply = try ProviderAnswer.validate(prepared, findings: findings, calls: proposals, measured: measured,
                                                outputBytes: size, reportedUSD: reportedUSD, response: raw)
        return (reply, text)
    }
}

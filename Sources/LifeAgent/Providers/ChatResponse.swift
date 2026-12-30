import CoreFoundation
import Foundation
import LifeCore

/// A stream is provisional UI feedback only. Never display raw provider events, tool arguments,
/// reasoning fields or other untrusted metadata. Decode complete UTF-8/JSON escapes across chunks.
private struct PublicText {
    private enum Path { case root, findings, finding, statement, document, other }
    let format: AgentOutputFormat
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
    private var documentTail = ""

    init(_ format: AgentOutputFormat) { self.format = format }

    mutating func append(_ delta: String) -> String {
        var emitted = ""
        for scalar in delta.unicodeScalars {
            guard !stopped else { break }
            if inString {
                if !escaped, scalar == "\"" {
                    if capturing { emitted += visibleSuffix() }
                    // Only $.findings[*].statement or $.document can be previewed.
                    // Tool proposals and reasoning metadata stay hidden.
                    if path.last == .root && token == "\"findings" { key = .findings }
                    if path.last == .root && token == "\"document" && !capturing { key = .document }
                    if path.last == .finding && token == "\"statement" && !capturing { key = .statement }
                    inString = false
                    capturing = false
                } else {
                    token.unicodeScalars.append(scalar)
                    if token.utf8.count > (format == .evidence ? 8_192 : 131_073) { stopped = true }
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
                    capturing = format == .evidence ? awaitingValue == .statement : awaitingValue == .document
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
        if format != .evidence {
            // Decode only the pending suffix. Keep a split escape or surrogate
            // pair for the next delta, and check tags spanning adjacent deltas.
            guard token.utf8.count > 1 else { return "" }
            guard let value = try? JSONDecoder().decode(String.self, from: Data((token + "\"").utf8)) else {
                if token.utf8.count > 8_192 { stopped = true }
                return ""
            }
            let joined = documentTail + value
            guard AgentOutputFormat.isDisplayable(joined) else { stopped = true; return "" }
            documentTail = String(joined.unicodeScalars.suffix(16))
            token = "\""
            return value
        }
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
                         response: Data, document: String? = nil,
                         completedFields: (String) -> Void = { _ in }) throws -> ModelReply {
        let problem = ModelError(.invalidResponse)
        var fieldText: String?
        if !calls.isEmpty {
            guard document == nil, findings.isEmpty, calls.count <= (prepared.profile.provider == .apple ? 1 : 8)
            else { throw problem }
            for call in calls {
                guard prepared.request.tools.contains(where: { $0.name == call.name }),
                      call.arguments.count <= 32_768,
                      (try? ProviderPrompt.checked(call.arguments)) != nil
                else { throw problem }
            }
        } else if prepared.request.format == .evidence {
            guard !findings.isEmpty, document == nil else { throw problem }
            do { try ReviewPrompt.validate(findings, inputs: prepared.request.inputs) }
            catch { throw problem }
            guard !findings.contains(where: {
                $0.statement.unicodeScalars.contains(where: { $0.properties.isBidiControl })
            }) else { throw problem }
        } else {
            guard findings.isEmpty, let document else { throw problem }
            fieldText = try AgentOutputFormat.checkedFieldText(document, as: prepared.request.format,
                                                               jsonKeys: prepared.request.jsonKeys)
        }
        let profile = prepared.profile
        // If a provider omits usage, make that visible. The reservation remains the conservative
        // upper bound; this estimate is never used to authorize another request.
        if let (input, output) = measured {
            guard (0...prepared.maximumInputTokens).contains(input), (0...profile.maxOutputTokens).contains(output)
            else { throw ModelError(.contextExceeded) }
        }
        // A nonempty request and reply cannot both be accounted for by zero
        // tokens. Some local servers use zero as a missing-counter sentinel.
        let input = measured?.0 ?? 0, output = measured?.1 ?? 0
        let countedInput = input > 0 ? input : (prepared.payload.count + 2) / 3
        let countedOutput = output > 0 ? output : min(profile.maxOutputTokens, (outputBytes + 2) / 3)
        let cost = reportedUSD ?? profile.cost(input: countedInput, output: countedOutput)
        let usage = ModelUsage(inputTokens: countedInput, outputTokens: countedOutput, estimated: input == 0 || output == 0,
                               costUSD: cost, costEstimated: reportedUSD == nil && profile.usesNetwork && cost != nil)
        let receipt = try ProviderPrompt.json([
            "operation": prepared.id.uuidString, "request": digest(prepared.payload), "response": digest(response)
        ])
        if let fieldText, !fieldText.isEmpty { completedFields(fieldText) }
        return ModelReply(findings: findings, toolCalls: calls, usage: usage, receipt: receipt, document: document)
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
    private var generationStarted = false
    private var completion: String?
    private var content = ""
    private var partial: PublicText
    private var calls: [Int: Proposal] = [:]
    private var measured: (Int, Int)?
    private var reportedUSD: Double?
    private let bad = ModelError(.invalidResponse)

    init(_ prepared: PreparedModelRequest) {
        self.prepared = prepared
        partial = PublicText(prepared.request.format)
    }

    /// A malformed or oversized frame after dispatch can interrupt a still-running
    /// generation. Only a terminal response can be classified as a known bad answer.
    func deliveryFailure(_ issue: ModelError) -> ModelError {
        let ambiguous = [.invalidResponse, .tooLarge].contains(issue.kind) && !done &&
            (plain != true || completion == nil)
        return withReportedCost(ambiguous ? ModelError(.outcomeUnknown) : issue)
    }

    /// Independently preserve bounded billing metadata from frames already read;
    /// the output can still be invalid or an outstanding operation ambiguous.
    func withReportedCost(_ issue: ModelError) -> ModelError {
        let cost = reportedUSD ?? issue.reportedCostUSD
        return ModelError(issue.kind, httpStatus: issue.httpStatus, retryAfterSeconds: issue.retryAfterSeconds,
                          reportedCostUSD: cost)
    }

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
        if let failure = fields["error"] as? Fields, !generationStarted, measured == nil, reportedUSD == nil,
           fields["usage"] == nil, fields["choices"] == nil {
            let codes = [failure["code"] as? String, failure["type"] as? String].compactMap { $0 }
            if codes.contains("rate_limit_exceeded") || codes.contains("rate_limit_error") {
                let wait = MCPFrame.integer(failure["retry_after"]).flatMap { $0 >= 0 ? min($0, 604_800) : nil }
                throw ModelError(.rateLimited, retryAfterSeconds: wait)
            }
        }
        guard fields["error"] == nil else { throw bad }
        if let model = fields["model"] as? String, !model.isEmpty, model != prepared.profile.model {
            // The endpoint must not silently substitute another model.
            throw bad
        }
        if let usage = fields["usage"] as? Fields { try readUsage(usage) }
        guard let choices = fields["choices"] as? [Fields], choices.count <= 1 else { throw bad }
        guard let choice = choices.first else { return "" }
        generationStarted = true
        guard completion == nil, choice["index"] == nil || MCPFrame.integer(choice["index"]) == 0,
              let message = choice[streaming ? "delta" : "message"] as? Fields,
              message["content"] == nil || message["content"] is NSNull || message["content"] is String,
              message["tool_calls"] == nil || message["tool_calls"] is NSNull || message["tool_calls"] is [Fields],
              message["function_call"] == nil || message["function_call"] is NSNull,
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
                let ordinal = entry["index"] == nil && !streaming ? position : MCPFrame.integer(entry["index"]) ?? -1
                guard (0..<8).contains(ordinal), let function = entry["function"] as? Fields,
                      function["name"] == nil || function["name"] is String,
                      function["arguments"] == nil || function["arguments"] is String,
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
        // A later shard can introduce a duplicate or undeclared key. This also
        // protects contracts whose own field happens to be called "document".
        return prepared.request.jsonKeys.isEmpty ? partial.append(delta) : ""
    }

    private mutating func readUsage(_ fields: Fields) throws {
        if fields["prompt_tokens"] != nil || fields["completion_tokens"] != nil {
            guard let input = MCPFrame.integer(fields["prompt_tokens"]),
                  let output = MCPFrame.integer(fields["completion_tokens"]), input >= 0, output >= 0,
                  input >= (measured?.0 ?? 0), output >= (measured?.1 ?? 0) else { throw bad }
            measured = (input, output)
        }
        if let cost = fields["cost_usd"] {
            guard let number = cost as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1_000_000).contains(number.doubleValue),
                  number.doubleValue >= (reportedUSD ?? 0) else { throw bad }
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
        var document: String?
        if !proposals.isEmpty {
            guard completion == "tool_calls", content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw bad }
        } else if !prepared.request.jsonKeys.isEmpty {
            guard completion == "stop" else { throw bad }
            // The document validator parses this direct object with MCPFrame
            // and projects values only after the full envelope is accepted.
            document = content
        } else {
            guard completion == "stop" else { throw bad }
            let result = try ProviderPrompt.checked(Data(content.utf8), maxBytes: 131_072)
            guard result.count == 1 else { throw bad }
            if prepared.request.format == .evidence {
                guard let entries = result["findings"] as? [Fields], entries.count <= 32 else { throw bad }
                findings = try entries.map { entry in
                    guard entry.count == 2, let statement = entry["statement"] as? String,
                          let sources = entry["citations"] as? [Any], sources.count <= 64 else { throw bad }
                    let numbers = sources.compactMap(MCPFrame.integer)
                    guard numbers.count == sources.count else { throw bad }
                    return ModelFinding(statement: statement, citations: numbers)
                }
            } else {
                document = result["document"] as? String
            }
        }
        let size = content.utf8.count + proposals.reduce(0) { $0 + $1.name.utf8.count + $1.arguments.count }
        let reply = try ProviderAnswer.validate(prepared, findings: findings, calls: proposals, measured: measured,
                                                outputBytes: size, reportedUSD: reportedUSD, response: raw,
                                                document: document) { text += $0 }
        return (reply, text)
    }
}

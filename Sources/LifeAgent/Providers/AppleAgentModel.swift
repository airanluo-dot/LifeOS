import Foundation

#if canImport(FoundationModels) && os(macOS)
import FoundationModels

@Generable
private struct DeviceFinding {
    @Guide(description: "One public observation in the source language, without links or citation markers")
    var statement: String
    @Guide(description: "One-based original source numbers from citableSourceIndices")
    var citations: [Int]
}

@Generable
private struct DeviceCall {
    @Guide(description: "Exact name of a listed read-only tool")
    var name: String
    @Guide(description: "JSON object as a string containing only parameters matching the listed schema")
    var arguments: String
}

@Generable
private struct DeviceReport {
    @Guide(description: "Evidence-based observations, or an empty list when proposing a tool")
    var findings: [DeviceFinding]
    @Guide(description: "Empty unless a tool is listed and needed. Propose at most one tool at a time.")
    var toolCalls: [DeviceCall]
}
#endif

enum AppleAgentModel {
    static var available: Bool {
        #if canImport(FoundationModels) && os(macOS)
        if case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    static func perform(_ prepared: PreparedModelRequest, stream: @escaping ModelStream) async throws -> ModelReply {
        #if canImport(FoundationModels) && os(macOS)
        guard available else { throw ModelError(.unavailable) }
        let (results, output) = AsyncStream<Result<ModelReply, ModelError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task {
            do { output.yield(.success(try await generate(prepared, stream: stream))) }
            catch let error as ModelError { output.yield(.failure(error)) }
            catch is CancellationError { output.yield(.failure(ModelError(.cancelled))) }
            catch let error as LanguageModelError { output.yield(.failure(classify(error))) }
            catch is SystemLanguageModel.Error { output.yield(.failure(ModelError(.unavailable))) }
            catch { output.yield(.failure(ModelError(.invalidResponse))) }
        }
        let timer = Task {
            do {
                try await Task.sleep(for: .seconds(prepared.profile.timeoutSeconds))
                output.yield(.failure(ModelError(.timedOut)))
            } catch { /* The model returned first. */ }
        }
        defer { worker.cancel(); timer.cancel(); output.finish() }
        for await result in results {
            guard !Task.isCancelled else { throw ModelError(.cancelled) }
            return try result.get()
        }
        throw ModelError(.cancelled)
        #else
        throw ModelError(.unavailable)
        #endif
    }

    #if canImport(FoundationModels) && os(macOS)
    /// Do not forward framework debug descriptions, refusal text or provider metadata.
    static func classify(_ error: LanguageModelError) -> ModelError {
        switch error {
        case .rateLimited(let detail):
            let retry = detail.resetDate.map { Int(max(0, min(86_400, ceil($0.timeIntervalSinceNow)))) }
            return ModelError(.rateLimited, retryAfterSeconds: retry)
        case .contextSizeExceeded: return ModelError(.contextExceeded)
        case .timeout: return ModelError(.timedOut)
        case .refusal, .guardrailViolation: return ModelError(.rejected)
        case .unsupportedCapability, .unsupportedGenerationGuide, .unsupportedLanguageOrLocale,
             .unsupportedTranscriptContent: return ModelError(.capabilityUnavailable)
        default: return ModelError(.invalidResponse)
        }
    }

    private static func generate(_ prepared: PreparedModelRequest, stream: @escaping ModelStream) async throws -> ModelReply {
        let profile = prepared.profile
        let model = SystemLanguageModel.default
        let body = try ProviderPrompt.checked(prepared.payload, maxBytes: 1_048_576)
        guard let instructions = body["instructions"] as? String, let prompt = body["prompt"] as? String
        else { throw ModelError(.invalidInput) }
        let promptCount = try await model.tokenCount(for: Prompt(prompt))
        let instructionCount = try await model.tokenCount(for: Instructions(instructions))
        let schemaCount = try await model.tokenCount(for: DeviceReport.generationSchema)
        let total = promptCount + instructionCount + schemaCount + 64
        guard total <= prepared.maximumInputTokens, total + profile.maxOutputTokens <= model.contextSize
        else { throw ModelError(.contextExceeded) }
        try Task.checkCancellation()
        // A fresh session never receives executable Tools. Tool calls are structured proposals
        // and the host resolves them through the same authorization path as HTTP providers.
        let session = LanguageModelSession(model: model, instructions: instructions)
        let options = GenerationOptions(samplingMode: nil, temperature: profile.temperature,
                                        maximumResponseTokens: profile.maxOutputTokens)
        let response = session.streamResponse(to: prompt, generating: DeviceReport.self,
                                              includeSchemaInPrompt: true, options: options)
        var emitted = ""
        for try await snapshot in response {
            try Task.checkCancellation()
            let raw = Data(snapshot.rawContent.jsonString.utf8)
            guard raw.count <= 131_072 else { throw ModelError(.tooLarge) }
            if let row = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
               let findings = row["findings"] as? [[String: Any]] {
                let statements = findings.compactMap { $0["statement"] as? String }
                guard statements.count <= 32, statements.allSatisfy({ text in
                    text.utf8.count <= 1_024 && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
                        && !text.contains("[") && !text.contains("]")
                }) else { continue }
                let current = statements.joined(separator: "\n")
                if current.utf8.count > emitted.utf8.count, current.utf8.starts(with: emitted.utf8),
                   !current.contains("<"), !current.contains(">"), !current.contains("://"),
                   !current.unicodeScalars.contains(where: { $0.properties.isBidiControl }) {
                    stream(String(decoding: current.utf8.dropFirst(emitted.utf8.count), as: UTF8.self))
                    emitted = current
                }
            }
        }
        let reply = try await response.collect()
        try Task.checkCancellation()
        let findings = reply.content.findings.map { ModelFinding(statement: $0.statement, citations: $0.citations) }
        let calls = reply.content.toolCalls.map { ModelToolCall(name: $0.name, arguments: Data($0.arguments.utf8)) }
        let usage = (reply.usage.input.totalTokenCount, reply.usage.output.totalTokenCount)
        let bytes = Data(reply.rawContent.jsonString.utf8)
        return try ProviderAnswer.validate(prepared, findings: findings, calls: calls, measured: usage,
                                           outputBytes: bytes.count, response: bytes)
    }
    #endif
}

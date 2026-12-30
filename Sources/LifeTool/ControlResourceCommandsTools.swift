import Foundation
import LifeAgent
import LifeCore
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Only host-generated schemas, validated arguments and projected results are
/// decoded here. The MCP parser owns input validation and duplicate-key checks.
private enum ToolJSON: Codable {
    case object([String: Self]), array([Self]), text(String), flag(Bool), number(Int)

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let text = try? value.decode(String.self) { self = .text(text) }
        else if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
        else if let integer = try? value.decode(Int.self) { self = .number(integer) }
        else if let array = try? value.decode([Self].self) { self = .array(array) }
        else { self = .object(try value.decode([String: Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let fields): try value.encode(fields)
        case .array(let list): try value.encode(list)
        case .text(let text): try value.encode(text)
        case .flag(let flag): try value.encode(flag)
        case .number(let integer): try value.encode(integer)
        }
    }
}

private struct ToolDescription: Encodable {
    let id: String
    let name: String
    let description: String
    let version: Int
    let enabled: Bool
    let builtin: Bool
    let operation: String
    let capabilities: [ToolCapability]
    let manifestSHA256: String
    let inputSchema: ToolJSON
    let outputSchema: ToolJSON

    init(_ item: ToolDefinition) throws {
        id = item.id
        name = item.name
        description = item.description
        version = item.version
        enabled = item.enabled
        builtin = item.isBuiltin
        operation = item.operationName
        capabilities = item.capabilities
        manifestSHA256 = try digest(item.manifest())
        inputSchema = try JSONDecoder().decode(ToolJSON.self, from: item.inputSchema)
        outputSchema = try JSONDecoder().decode(ToolJSON.self, from: item.outputSchema)
    }
}

private struct ToolChange: Encodable {
    let catalog: String?
    let fileSHA256: String?
    let installed: ToolDescription?
    let proposed: ToolDescription
    let required: [String]
    let nextCommand: String?
}

private struct ToolAccess: Encodable {
    let catalog: String?
    let tools: [ToolDescription]
    let inputs: [String]
    let arguments: ToolJSON?
    let argumentsSHA256: String?
    let maxCalls: Int
    let maxBytes: Int
    let seconds: Int
}

extension ResourceCommand {
    func tools() async throws {
        switch action {
        case "install", "inspect", "rollback", "enable", "disable", "uninstall":
            try await updateTool()
        case "call", "mcp":
            try await useTools()
        case "list", "versions", "export":
            try require(action == "list" ? 0 : action == "versions" ? 1 : 2)
            let registry = ToolRegistry(library: try library(write: false))
            let snapshot = try await registry.snapshotCatalog()
            if action == "list" {
                try json(snapshot.tools.map(ToolDescription.init))
                return
            }
            guard let item = snapshot.tools.first(where: { $0.id == fields[0] })
            else { throw ToolboxError.unavailable }
            if action == "versions" {
                let previous = try await registry.previousReleases(item.id, reviewed: snapshot)
                try json(([item] + previous).map(ToolDescription.init))
            } else {
                let format = try ControlCommand.format(fields[1])
                try ControlCommand.output(ToolExchange.encode(item, as: format), path: fields[1])
            }
        default: throw ToolFailure.usage
        }
    }

    private func updateTool() async throws {
        let operation = action == "inspect" ? "install" : action
        let needsGrant = ["install", "rollback", "enable"].contains(operation)
        var options = Set<String>()
        if operation == "install" { options.insert("--tool") }
        if action != "inspect", commit {
            options.insert("--confirm")
            if needsGrant { options.insert("--allow") }
        }
        try require(operation == "rollback" ? 2 : 1, allowing: options)
        let db = try library(write: commit)
        let registry = ToolRegistry(library: db)
        let snapshot = try await registry.snapshotCatalog()
        let item: ToolDefinition
        var fileDigest: String?
        if operation == "install" {
            guard (flags["--tool"] ?? []).count <= 1 else { throw ToolFailure.usage }
            let data = try ControlCommand.input(fields[0])
            fileDigest = digest(data)
            let format = try ControlCommand.format(fields[0])
            let available = try ToolExchange.candidates(data, as: format)
            let candidate: ToolDefinition
            if let id = value("--tool") {
                guard let match = available.first(where: { $0.id == id }) else { throw ToolboxError.unavailable }
                candidate = match
            } else if available.count == 1 {
                candidate = available[0]
            } else {
                guard !commit else { throw ControlFailure.approvalRequired }
                struct Choices: Encodable {
                    let action = "tools.choose"
                    let tools: [ToolDescription]
                }
                try json(Choices(tools: available.map(ToolDescription.init)))
                return
            }
            item = try await registry.negotiate(candidate.manifest(), allowing: Set(ToolCapability.allCases))
        } else {
            guard let active = snapshot.tools.first(where: { $0.id == fields[0] })
            else { throw ToolboxError.unavailable }
            if operation == "rollback" {
                let releases = try await registry.previousReleases(active.id, reviewed: snapshot)
                guard let candidate = releases.first(where: { String($0.version) == fields[1] })
                else { throw ToolboxError.versionConflict }
                item = candidate
            } else {
                guard operation != "uninstall" || !active.isBuiltin else { throw ToolboxError.permissionDenied }
                item = active
            }
        }
        let installed = snapshot.tools.first { $0.id == item.id }
        let needsEnable = operation == "install" && installed?.enabled == false && installed?.version == item.version
        if needsEnable, try installed?.manifest() != item.manifest() { throw ToolboxError.versionConflict }
        let required = needsGrant && !needsEnable ? item.capabilities : []
        let plan = try ToolChange(catalog: snapshot.ref?.url.absoluteString, fileSHA256: fileDigest,
                                  installed: installed.map(ToolDescription.init),
                                  proposed: ToolDescription(item), required: required.map(\.rawValue).sorted(),
                                  nextCommand: needsEnable ? "lifeos control tools enable DB " + item.id : nil)
        let request = try review(needsEnable ? "tools.enableRequired" : "tools." + operation, plan, library: db)
        guard try confirmed(request) else { return }
        guard !needsEnable else { throw ControlFailure.approvalRequired }
        guard (flags["--allow"] ?? []).sorted() == plan.required else { throw ToolboxError.permissionDenied }
        switch operation {
        case "install": try await registry.install(item.manifest(), approving: Set(required), reviewed: snapshot)
        case "rollback": try await registry.rollback(item.id, to: item.version, approving: Set(required), reviewed: snapshot)
        case "enable": try await registry.enable(item.id, approving: Set(required), reviewed: snapshot)
        case "disable": try await registry.disable(item.id, reviewed: snapshot)
        case "uninstall": try await registry.uninstall(item.id, reviewed: snapshot)
        default: throw ToolFailure.usage
        }
        struct Receipt: Encodable {
            let action: String
            let confirmation: String
            let catalog: String?
            let current: ToolDescription?
        }
        let after = try await registry.snapshotCatalog()
        let current = after.tools.first { $0.id == item.id }
        try json(Receipt(action: request.action, confirmation: request.sha256, catalog: after.ref?.url.absoluteString,
                         current: try current.map(ToolDescription.init)))
    }

    private func useTools() async throws {
        let stdio = action == "mcp"
        let requested = stdio ? flags["--tool"] ?? [] : Array(fields.prefix(1))
        let pins = try fields.dropFirst(stdio ? 0 : 2).map(ControlCommand.pin)
        guard (1...64).contains(pins.count), Set(pins).count == pins.count,
              !requested.isEmpty, Set(requested).count == requested.count else { throw ToolFailure.usage }
        let options: Set<String> = stdio ? ["--tool", "--calls", "--bytes", "--seconds"] : []
        try require(pins.count + (stdio ? 0 : 2), allowing: options.union(["--read", "--confirm"]))
        guard commit == (value("--read") != nil) else { throw ControlFailure.approvalRequired }
        let db = try library(write: false)
        let registry = ToolRegistry(library: db)
        let snapshot = try await registry.snapshotCatalog()
        let approved = try requested.map { id in
            guard let item = snapshot.tools.first(where: { $0.id == id && $0.enabled })
            else { throw ToolboxError.permissionDenied }
            return item
        }
        let args: Data? = try stdio ? nil : ControlCommand.input(fields[1], limit: ScopedToolSession.maximumFrameBytes)
        if let args { try approved[0].validateArguments(args, inputCount: pins.count) }
        for pin in pins {
            guard pin.library == db.id, (try? await db.excerpt(pin, as: .selection(pins))) != nil
            else { throw ToolboxError.unavailable }
        }
        let access = try ToolAccess(
            catalog: snapshot.ref?.url.absoluteString, tools: approved.map(ToolDescription.init),
            inputs: pins.map { $0.url.absoluteString },
            arguments: args.map { try JSONDecoder().decode(ToolJSON.self, from: $0) },
            argumentsSHA256: args.map(digest),
            maxCalls: limit("--calls", fallback: stdio ? 64 : 1, maximum: 512),
            maxBytes: limit("--bytes", fallback: stdio ? 1_048_576 : 131_072, maximum: 8_388_608),
            seconds: limit("--seconds", fallback: stdio ? 600 : 60, maximum: 3_600)
        )
        let request = try review("tools." + action, access, library: db)
        guard try confirmed(request) else { return }
        let session = try await registry.open(inputs: pins, tools: Set(requested), maxCalls: access.maxCalls,
                                              maxBytes: access.maxBytes, validFor: Double(access.seconds),
                                              expected: approved, reviewed: snapshot)
        do {
            if let args {
                let result = try await session.invoke(name: requested[0], arguments: args)
                struct Receipt: Encodable {
                    let confirmation: String
                    let result: ToolJSON
                    let references: [String]
                    let bytes: Int
                    let digest: String
                }
                try json(Receipt(confirmation: request.sha256,
                                 result: try JSONDecoder().decode(ToolJSON.self, from: Data(result.text.utf8)),
                                 references: result.references.map { $0.url.absoluteString },
                                 bytes: result.bytes, digest: result.digest))
            } else {
                try await Self.serve(session)
            }
            await session.revoke()
        } catch {
            await session.revoke()
            throw error
        }
    }

    /// Serial stdio, bounded before decoding and at most one request in flight.
    /// Polling lets an unused grant expire even if the peer keeps its pipe open.
    private static func serve(_ session: ToolSession) async throws {
        var frame = Data()
        var incoming = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while !(await session.usage.closed) {
            try Task.checkCancellation()
            let ready = poll(&incoming, 1, 500)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw LibraryError.offline }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw LibraryError.offline }
            if count == 0 { break }
            for byte in buffer.prefix(count) {
                if byte == 10 {
                    if frame.last == 13 { frame.removeLast() }
                    if let reply = await session.handle(frame) {
                        try FileHandle.standardOutput.write(contentsOf: reply + Data([10]))
                    }
                    frame.removeAll(keepingCapacity: true)
                } else {
                    guard frame.count < ScopedToolSession.maximumFrameBytes else { throw LibraryError.tooLarge }
                    frame.append(byte)
                }
            }
        }
        guard frame.isEmpty else { throw LibraryError.malformed }
    }
}

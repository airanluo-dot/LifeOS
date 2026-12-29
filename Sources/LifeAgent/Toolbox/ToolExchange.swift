import Foundation

/// A tool's own JSON stays byte-for-byte installable. Other formats use the
/// same versioned control bundle as workflows. Extraction has no side effects.
public enum ToolExchange {
    public static func encode(_ item: ToolDefinition, as format: ExchangeFormat) throws -> Data {
        if format == .json { return try item.manifest() }
        let bundle = try ControlBundle(tools: [ControlTool(item)])
        return try bundle.encoded(as: format)
    }

    /// Return only installable declarations. Ignore compiled tools and never
    /// instantiate the other Agents, workflows or imported execution history.
    public static func candidates(_ data: Data, as format: ExchangeFormat) throws -> [ToolDefinition] {
        guard data.count <= ControlExchange.maximumFileBytes else { throw ExchangeError.quota }
        if format == .json {
            do {
                let declaration = try ToolDefinition.decode(data)
                guard !declaration.isBuiltin else { throw ToolboxError.permissionDenied }
                return [declaration]
            } catch let problem as ToolboxError {
                guard let package = try? ControlBundle.decode(data, as: format) else { throw problem }
                return try extract(package)
            }
        }
        return try extract(ControlBundle.decode(data, as: format))
    }

    private static func extract(_ package: ControlBundle) throws -> [ToolDefinition] {
        let values = try package.tools.map { try $0.definition() }.filter { !$0.isBuiltin }
        guard !values.isEmpty else { throw ToolboxError.unavailable }
        return values
    }
}

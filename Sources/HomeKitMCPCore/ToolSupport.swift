import Foundation

public struct ToolError: Error {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public enum ToolOutcome {
    case success(Any)
    case failure(String)

    public var mcpResult: [String: Any] {
        switch self {
        case .success(let value):
            let text = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "\(value)"
            var result: [String: Any] = ["content": [["type": "text", "text": text]], "isError": false]
            if let object = value as? [String: Any] {
                result["structuredContent"] = object
            } else if let array = value as? [Any] {
                result["structuredContent"] = ["items": array]
            }
            return result
        case .failure(let message):
            return ["content": [["type": "text", "text": message]], "isError": true]
        }
    }
}

public struct ToolArguments {
    private let values: [String: Any]
    public init(_ values: [String: Any]) { self.values = values }

    public func string(_ key: String) -> String? {
        guard let value = values[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func required(_ key: String) throws -> String {
        guard let value = string(key) else { throw ToolError("Missing required argument `\(key)`") }
        return value
    }

    public func requiredName(_ key: String) throws -> String {
        let value = try required(key)
        guard value.count <= 64 else { throw ToolError("`\(key)` is longer than 64 characters") }
        return value
    }
}

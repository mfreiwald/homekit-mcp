import Foundation

/// The matchable identity of a HomeKit object, free of HomeKit types so the rules can be tested.
public struct Candidate {
    public let uuid: UUID
    public let name: String
    public let serial: String?
    /// Extra context for the candidate list in an ambiguity error, e.g. the room.
    public let detail: String?

    public init(uuid: UUID, name: String, serial: String? = nil, detail: String? = nil) {
        self.uuid = uuid
        self.name = name
        self.serial = serial
        self.detail = detail
    }

    func hasName(_ key: String) -> Bool { name.caseInsensitiveCompare(key) == .orderedSame }

    var label: String { "\(name) [\(uuid.uuidString)]" + (detail.map { " in \($0)" } ?? "") }
}

/// Exact matching for tool arguments: UUID, serial number or full name. Never substrings.
public enum ExactMatch {
    public static func resolve<T>(_ key: String, in items: [T], kind: String,
                                  candidate: (T) -> Candidate) throws -> T {
        let matches = items.filter {
            let item = candidate($0)
            return item.uuid.uuidString.caseInsensitiveCompare(key) == .orderedSame
                || item.serial == key
                || item.hasName(key)
        }
        guard let match = matches.first else {
            throw ToolError("No \(kind) matches '\(key)' exactly (UUID, name"
                + (kind == "accessory" ? " or serial_number" : "") + "). List them first.")
        }
        guard matches.count == 1 else { throw ambiguous(key, matches.map(candidate), kind: kind) }
        return match
    }

    /// The item that already carries `name`, for idempotent creation.
    public static func existing<T>(named name: String, in items: [T], kind: String,
                                   candidate: (T) -> Candidate) throws -> T? {
        let matches = items.filter { candidate($0).hasName(name) }
        guard matches.count <= 1 else { throw ambiguous(name, matches.map(candidate), kind: kind) }
        return matches.first
    }

    private static func ambiguous(_ key: String, _ matches: [Candidate], kind: String) -> ToolError {
        let plural = kind == "accessory" ? "accessories" : kind + "s"
        return ToolError("'\(key)' matches \(matches.count) \(plural); use a UUID: "
            + matches.map(\.label).joined(separator: "; "))
    }
}

/// Decides whether a zone membership write is needed.
public enum ZoneRules {
    public static func needsAdd(room: UUID, members: [UUID], defaultRoom: UUID) throws -> Bool {
        guard room != defaultRoom else { throw ToolError("The default room cannot be added to a zone.") }
        return !members.contains(room)
    }

    public static func needsRemove(room: UUID, members: [UUID]) -> Bool {
        members.contains(room)
    }
}

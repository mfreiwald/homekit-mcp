import Foundation

/// HomeKit names an accessory and each of its services separately. The Home app and Siri use the
/// service name, so a rename has to reach the service as well.
public enum AccessoryNaming {
    private static let battery = "00000096-0000-1000-8000-0026BB765291"

    /// Index of the service that carries the accessory's visible name, given the types of its
    /// user-interactive services. Nil when there is none, or when several services (a power strip's
    /// outlets) have names of their own.
    public static func indexOfNamedService(types: [String]) -> Int? {
        let named = types.indices.filter { types[$0].caseInsensitiveCompare(battery) != .orderedSame }
        return named.count == 1 ? named[0] : nil
    }
}

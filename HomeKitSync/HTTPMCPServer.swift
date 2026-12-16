import Foundation
import HomeKit
import HomeKitMCPCore
import Network

/// Loopback-only MCP server (Streamable HTTP, JSON responses) over the HomeKit framework.
///
/// This fork deliberately exposes **organisation** tools only: list homes, rooms, zones
/// and accessories; move accessories between rooms and rooms between zones; rename accessories,
/// rooms and zones; add rooms and zones.
/// It has no tools that read or write accessory characteristics (power, locks, doors,
/// thermostats). Device control belongs to Home Assistant.
///
/// Security model: binds to 127.0.0.1 only, rejects any request carrying an `Origin`
/// header and any `Host` header that is not a loopback name, so a web page in a local
/// browser cannot drive it (DNS rebinding / CSRF). There is no authentication beyond
/// "a process on this Mac".
class HTTPMCPServer: NSObject, HMHomeManagerDelegate {
    static let defaultPort: UInt16 = 3040
    static let serverName = "homekit-mcp"
    static let serverVersion = "2.0.0"
    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private static let maxRequestBytes = 1_048_576
    private static let writeTimeout: TimeInterval = 10

    private let homeManager = HMHomeManager()
    private var homesLoaded = false
    /// Serial numbers read explicitly from the Accessory Information service, keyed by accessory UUID.
    /// `HMCharacteristic.value` is not pre-populated for this characteristic on recent macOS.
    private var serialCache: [UUID: String] = [:]
    let port: UInt16
    private var listener: NWListener?

    override init() {
        let env = ProcessInfo.processInfo.environment["HOMEKIT_MCP_PORT"].flatMap(UInt16.init)
        port = env ?? Self.defaultPort
        super.init()
        log("Starting \(Self.serverName) \(Self.serverVersion) on 127.0.0.1:\(port)")
        homeManager.delegate = self
        startListener()
    }

    deinit {
        listener?.cancel()
    }

    // MARK: - HMHomeManagerDelegate

    func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        homesLoaded = true
        let summary = manager.homes
            .map { "\($0.name) (\($0.accessories.count) accessories, \($0.rooms.count) rooms)" }
            .joined(separator: ", ")
        log("Homes loaded: \(manager.homes.count) [\(summary)]")
        refreshSerialNumbers()
    }

    private func refreshSerialNumbers() {
        var found = 0
        var pending = 0
        var read = 0
        let accessories = homeManager.homes.flatMap(\.accessories)
        for accessory in accessories {
            guard let characteristic = serialCharacteristic(of: accessory) else { continue }
            found += 1
            if let value = characteristic.value as? String, !value.isEmpty {
                serialCache[accessory.uniqueIdentifier] = value
                read += 1
                continue
            }
            pending += 1
            characteristic.readValue { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    pending -= 1
                    if error == nil, let value = characteristic.value as? String, !value.isEmpty {
                        self.serialCache[accessory.uniqueIdentifier] = value
                        read += 1
                    } else {
                        let reason = error.map { "\($0)" } ?? "empty value"
                        self.log("Serial number of [\(accessory.uniqueIdentifier)] not read: \(reason)")
                    }
                    if pending == 0 {
                        self.log("Serial numbers: \(read) of \(accessories.count) accessories "
                            + "(\(found) expose the characteristic)")
                    }
                }
            }
        }
        if pending == 0 {
            log("Serial numbers: \(read) of \(accessories.count) accessories (\(found) expose the characteristic)")
        }
        if found == 0, let sample = accessories.first {
            let types = sample.services
                .first { $0.serviceType == HMServiceTypeAccessoryInformation }?
                .characteristics.map(\.characteristicType) ?? []
            log("No serial characteristic; Accessory Information of '\(sample.name)' has: \(types)")
        }
    }

    func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        log("HomeKit authorization status: \(describe(status))")
    }

    // MARK: - Listener

    private func startListener() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            log("Invalid port \(port)")
            return
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.log("Listening on 127.0.0.1:\(self?.port ?? 0)")
                case .failed(let error):
                    self?.log("Listener failed: \(error); exiting so launchd restarts us")
                    exit(1)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            log("Failed to create listener: \(error); exiting")
            exit(1)
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: .main)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }

            if buffer.count > Self.maxRequestBytes {
                self.sendPlain(connection, status: 413, message: "Payload Too Large")
                return
            }
            switch HTTPRequest.parse(buffer) {
            case .complete(let request):
                self.route(request, on: connection)
            case .incomplete where !isComplete:
                self.receive(on: connection, buffer: buffer)
            case .incomplete, .invalid:
                self.sendPlain(connection, status: 400, message: "Bad Request")
            }
        }
    }

    // MARK: - HTTP routing

    private func route(_ request: HTTPRequest, on connection: NWConnection) {
        if let reason = request.rejectionReason {
            log("Rejected \(request.method) \(request.path): \(reason)")
            sendPlain(connection, status: 403, message: "Forbidden")
            return
        }

        switch (request.method, request.path) {
        case ("POST", "/mcp"):
            handleJSONRPC(request.body, on: connection)
        case ("GET", "/mcp"):
            // No server-initiated SSE stream; the spec allows 405 here.
            sendPlain(connection, status: 405, message: "Method Not Allowed", extraHeaders: ["Allow": "POST"])
        case ("DELETE", "/mcp"):
            sendPlain(connection, status: 405, message: "Method Not Allowed", extraHeaders: ["Allow": "POST"])
        case ("GET", "/"), ("GET", "/health"):
            sendJSON(connection, status: 200, object: healthObject())
        default:
            sendPlain(connection, status: 404, message: "Not Found")
        }
    }

    /// Short human-readable status for the menu-bar item.
    func statusLines() -> [String] {
        var lines = ["Listening on 127.0.0.1:\(port)",
                     "HomeKit: \(describe(homeManager.authorizationStatus))"]
        if !homesLoaded {
            lines.append("Loading homes…")
        }
        for home in homeManager.homes {
            lines.append("\(home.name): \(home.accessories.count) accessories, \(home.rooms.count) rooms")
        }
        return lines
    }

    private func healthObject() -> [String: Any] {
        [
            "status": homesLoaded ? "ok" : "starting",
            "server": Self.serverName,
            "version": Self.serverVersion,
            "authorization": describe(homeManager.authorizationStatus),
            "homes": homeManager.homes.map { ["name": $0.name, "accessories": $0.accessories.count, "rooms": $0.rooms.count] }
        ]
    }

    // MARK: - JSON-RPC

    private func handleJSONRPC(_ body: Data, on connection: NWConnection) {
        guard let object = try? JSONSerialization.jsonObject(with: body) else {
            sendJSON(connection, status: 400, object: rpcError(id: NSNull(), code: -32700, message: "Parse error"))
            return
        }
        // Batches are not used by current MCP clients; reject them explicitly.
        guard let message = object as? [String: Any], let method = message["method"] as? String else {
            sendJSON(connection, status: 400, object: rpcError(id: NSNull(), code: -32600, message: "Invalid Request"))
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]

        guard let id = message["id"], !(id is NSNull) else {
            // Notification (e.g. notifications/initialized): acknowledge without a body.
            sendEmpty(connection, status: 202)
            return
        }

        let reply: (Result<[String: Any], RPCFailure>) -> Void = { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                self.sendJSON(connection, status: 200, object: ["jsonrpc": "2.0", "id": id, "result": value])
            case .failure(let failure):
                self.sendJSON(connection, status: 200, object: self.rpcError(id: id, code: failure.code, message: failure.message))
            }
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.supportedProtocolVersions[0]
            reply(.success([
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": Self.serverName, "version": Self.serverVersion],
                "instructions": Self.instructions
            ]))
        case "ping":
            reply(.success([:]))
        case "tools/list":
            reply(.success(["tools": ToolCatalog.tools]))
        case "tools/call":
            guard let name = params["name"] as? String else {
                reply(.failure(RPCFailure(code: -32602, message: "Missing tool name")))
                return
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            callTool(name, arguments: arguments) { outcome in
                reply(.success(outcome.mcpResult))
            }
        default:
            reply(.failure(RPCFailure(code: -32601, message: "Method not found: \(method)")))
        }
    }

    private func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    static let instructions = """
        Apple Home (HomeKit) organisation tools for this household. Use them to read and \
        fix rooms, zones and names in the Apple Home app; they cannot switch, lock or unlock \
        anything (use Home Assistant for device control). Accessories bridged from Home \
        Assistant report their HA entity_id as serial_number, so you can address them by \
        entity_id. Write tools need an exact match (UUID, serial_number or full name); \
        call list_accessories / list_rooms / list_zones first.
        """

    // MARK: - Tools

    private func callTool(_ name: String, arguments: [String: Any], completion: @escaping (ToolOutcome) -> Void) {
        guard homesLoaded else {
            completion(.failure("HomeKit has not loaded homes yet (authorization: "
                + "\(describe(homeManager.authorizationStatus))). Try again in a few seconds."))
            return
        }
        let args = ToolArguments(arguments)
        do {
            switch name {
            case "list_homes":
                completion(.success(listHomes()))
            case "list_rooms":
                completion(.success(try listRooms(home: args.string("home"))))
            case "list_accessories":
                completion(.success(try listAccessories(
                    home: args.string("home"), room: args.string("room"), query: args.string("query"))))
            case "set_accessory_room":
                let accessoryKey = try args.required("accessory")
                let roomKey = try args.required("room")
                try setAccessoryRoom(accessoryKey, roomKey, home: args.string("home"), completion: completion)
            case "rename_accessory":
                let accessoryKey = try args.required("accessory")
                let newName = try args.requiredName("new_name")
                try renameAccessory(accessoryKey, to: newName, home: args.string("home"), completion: completion)
            case "rename_room":
                let roomKey = try args.required("room")
                let newName = try args.requiredName("new_name")
                try renameRoom(roomKey, to: newName, home: args.string("home"), completion: completion)
            case "add_room":
                let roomName = try args.requiredName("name")
                try addRoom(named: roomName, home: args.string("home"), completion: completion)
            case "list_zones":
                completion(.success(try listZones(home: args.string("home"))))
            case "add_zone":
                let zoneName = try args.requiredName("name")
                try addZone(named: zoneName, home: args.string("home"), completion: completion)
            case "rename_zone":
                let zoneKey = try args.required("zone")
                let newName = try args.requiredName("new_name")
                try renameZone(zoneKey, to: newName, home: args.string("home"), completion: completion)
            case "add_room_to_zone":
                let roomKey = try args.required("room")
                let zoneKey = try args.required("zone")
                try addRoom(roomKey, toZone: zoneKey, home: args.string("home"), completion: completion)
            case "remove_room_from_zone":
                let roomKey = try args.required("room")
                let zoneKey = try args.required("zone")
                try removeRoom(roomKey, fromZone: zoneKey, home: args.string("home"), completion: completion)
            default:
                completion(.failure("Unknown tool: \(name)"))
            }
        } catch let error as ToolError {
            completion(.failure(error.message))
        } catch {
            completion(.failure(error.localizedDescription))
        }
    }

    private func listHomes() -> Any {
        homeManager.homes.map { home in
            [
                "name": home.name,
                "uuid": home.uniqueIdentifier.uuidString,
                "rooms": home.rooms.count,
                "accessories": home.accessories.count
            ] as [String: Any]
        }
    }

    private func listRooms(home homeKey: String?) throws -> Any {
        try homes(matching: homeKey).flatMap { home in
            ([home.roomForEntireHome()] + home.rooms).map { room in
                [
                    "home": home.name,
                    "name": room.name,
                    "uuid": room.uniqueIdentifier.uuidString,
                    "default_room": room.uniqueIdentifier == home.roomForEntireHome().uniqueIdentifier,
                    "accessories": home.accessories.filter { $0.room?.uniqueIdentifier == room.uniqueIdentifier }.count
                ] as [String: Any]
            }
        }
    }

    private func listAccessories(home homeKey: String?, room roomKey: String?, query: String?) throws -> Any {
        var result: [[String: Any]] = []
        for home in try homes(matching: homeKey) {
            let roomFilter = try roomKey.map { try resolveRoom($0, in: home) }
            for accessory in home.accessories {
                if let roomFilter, accessory.room?.uniqueIdentifier != roomFilter.uniqueIdentifier { continue }
                let serial = serialNumber(of: accessory)
                if let query, !query.isEmpty {
                    let needle = query.lowercased()
                    let haystack = [accessory.name, serial ?? "", accessory.room?.name ?? ""].map { $0.lowercased() }
                    if !haystack.contains(where: { $0.contains(needle) }) { continue }
                }
                result.append(describe(accessory, in: home, serial: serial))
            }
        }
        return result
    }

    private func setAccessoryRoom(_ accessoryKey: String, _ roomKey: String, home homeKey: String?,
                                  completion: @escaping (ToolOutcome) -> Void) throws {
        let (home, accessory) = try resolveAccessory(accessoryKey, home: homeKey)
        let room = try resolveRoom(roomKey, in: home)
        let from = accessory.room?.name ?? "(none)"
        if accessory.room?.uniqueIdentifier == room.uniqueIdentifier {
            completion(.success(["changed": false, "accessory": accessory.name, "room": room.name]))
            return
        }
        log("WRITE set_accessory_room \(accessory.name) [\(accessory.uniqueIdentifier)]: \(from) -> \(room.name)")
        perform({ done in home.assignAccessory(accessory, to: room, completionHandler: done) },
                completion: completion) {
            ["changed": true, "accessory": accessory.name, "from": from, "to": room.name]
        }
    }

    private func renameAccessory(_ accessoryKey: String, to newName: String, home homeKey: String?,
                                 completion: @escaping (ToolOutcome) -> Void) throws {
        let (_, accessory) = try resolveAccessory(accessoryKey, home: homeKey)
        let service = namedService(of: accessory)
        let old = service?.name ?? accessory.name
        if old == newName, accessory.name == newName {
            completion(.success(["changed": false, "accessory": old]))
            return
        }
        log("WRITE rename_accessory [\(accessory.uniqueIdentifier)]: \(old) -> \(newName)")
        perform({ done in
            let renameAccessory: () -> Void = {
                if accessory.name == newName { return done(nil) }
                accessory.updateName(newName, completionHandler: done)
            }
            guard let service, service.name != newName else { return renameAccessory() }
            service.updateName(newName) { error in
                if let error { done(error) } else { renameAccessory() }
            }
        }, completion: completion) {
            ["changed": true, "from": old, "to": newName, "uuid": accessory.uniqueIdentifier.uuidString]
        }
    }

    private func renameRoom(_ roomKey: String, to newName: String, home homeKey: String?,
                            completion: @escaping (ToolOutcome) -> Void) throws {
        let home = try singleHome(homeKey)
        let room = try resolveRoom(roomKey, in: home)
        let old = room.name
        if old == newName {
            completion(.success(["changed": false, "room": old]))
            return
        }
        log("WRITE rename_room [\(room.uniqueIdentifier)]: \(old) -> \(newName)")
        perform({ done in room.updateName(newName, completionHandler: done) }, completion: completion) {
            ["changed": true, "from": old, "to": newName, "uuid": room.uniqueIdentifier.uuidString]
        }
    }

    private func addRoom(named name: String, home homeKey: String?,
                         completion: @escaping (ToolOutcome) -> Void) throws {
        let home = try singleHome(homeKey)
        if let existing = try ExactMatch.existing(named: name, in: home.rooms, kind: "room", candidate: candidate) {
            completion(.success(["changed": false, "room": existing.name, "uuid": existing.uniqueIdentifier.uuidString]))
            return
        }
        log("WRITE add_room \(name) in \(home.name)")
        var created: HMRoom?
        perform({ done in
            home.addRoom(withName: name) { room, error in
                created = room
                done(error)
            }
        }, completion: completion) {
            ["changed": true, "room": name, "uuid": created?.uniqueIdentifier.uuidString ?? ""]
        }
    }

    // MARK: - Zones

    private func listZones(home homeKey: String?) throws -> Any {
        try homes(matching: homeKey).flatMap { home in
            home.zones.map { zone in
                [
                    "home": home.name,
                    "name": zone.name,
                    "uuid": zone.uniqueIdentifier.uuidString,
                    "rooms": zone.rooms.map { ["name": $0.name, "uuid": $0.uniqueIdentifier.uuidString] }
                ] as [String: Any]
            }
        }
    }

    private func addZone(named name: String, home homeKey: String?,
                         completion: @escaping (ToolOutcome) -> Void) throws {
        let home = try singleHome(homeKey)
        if let existing = try ExactMatch.existing(named: name, in: home.zones, kind: "zone", candidate: candidate) {
            let uuid = existing.uniqueIdentifier.uuidString
            completion(.success(["changed": false, "zone": existing.name, "uuid": uuid]))
            return
        }
        log("WRITE add_zone \(name) in \(home.name)")
        var created: HMZone?
        perform({ done in
            home.addZone(withName: name) { zone, error in
                created = zone
                done(error)
            }
        }, completion: completion) {
            ["changed": true, "zone": name, "uuid": created?.uniqueIdentifier.uuidString ?? ""]
        }
    }

    private func renameZone(_ zoneKey: String, to newName: String, home homeKey: String?,
                            completion: @escaping (ToolOutcome) -> Void) throws {
        let zone = try resolveZone(zoneKey, in: try singleHome(homeKey))
        let old = zone.name
        if old == newName {
            completion(.success(["changed": false, "zone": old]))
            return
        }
        log("WRITE rename_zone [\(zone.uniqueIdentifier)]: \(old) -> \(newName)")
        perform({ done in zone.updateName(newName, completionHandler: done) }, completion: completion) {
            ["changed": true, "from": old, "to": newName, "uuid": zone.uniqueIdentifier.uuidString]
        }
    }

    private func addRoom(_ roomKey: String, toZone zoneKey: String, home homeKey: String?,
                         completion: @escaping (ToolOutcome) -> Void) throws {
        let home = try singleHome(homeKey)
        let room = try resolveRoom(roomKey, in: home)
        let zone = try resolveZone(zoneKey, in: home)
        let result: [String: Any] = ["room": room.name, "zone": zone.name]
        guard try ZoneRules.needsAdd(room: room.uniqueIdentifier, members: zone.rooms.map(\.uniqueIdentifier),
                                     defaultRoom: home.roomForEntireHome().uniqueIdentifier) else {
            completion(.success(result.merging(["changed": false]) { $1 }))
            return
        }
        log("WRITE add_room_to_zone \(room.name) [\(room.uniqueIdentifier)] "
            + "-> \(zone.name) [\(zone.uniqueIdentifier)]")
        perform({ done in zone.addRoom(room, completionHandler: done) }, completion: completion) {
            result.merging(["changed": true]) { $1 }
        }
    }

    private func removeRoom(_ roomKey: String, fromZone zoneKey: String, home homeKey: String?,
                            completion: @escaping (ToolOutcome) -> Void) throws {
        let home = try singleHome(homeKey)
        let room = try resolveRoom(roomKey, in: home)
        let zone = try resolveZone(zoneKey, in: home)
        let result: [String: Any] = ["room": room.name, "zone": zone.name]
        guard ZoneRules.needsRemove(room: room.uniqueIdentifier, members: zone.rooms.map(\.uniqueIdentifier)) else {
            completion(.success(result.merging(["changed": false]) { $1 }))
            return
        }
        log("WRITE remove_room_from_zone \(room.name) [\(room.uniqueIdentifier)] "
            + "from \(zone.name) [\(zone.uniqueIdentifier)]")
        perform({ done in zone.removeRoom(room, completionHandler: done) }, completion: completion) {
            result.merging(["changed": true]) { $1 }
        }
    }

    /// Runs a HomeKit write and reports it once, with a timeout so a wedged daemon cannot hang the client.
    private func perform(_ operation: (@escaping (Error?) -> Void) -> Void,
                         completion: @escaping (ToolOutcome) -> Void,
                         success: @escaping () -> Any) {
        var finished = false
        let finish: (ToolOutcome) -> Void = { outcome in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                completion(outcome)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.writeTimeout) {
            finish(.failure("HomeKit did not answer within \(Int(Self.writeTimeout)) s; "
                + "re-read the state before retrying."))
        }
        operation { error in
            if let error {
                self.log("WRITE failed: \(error.localizedDescription)")
                finish(.failure(error.localizedDescription))
            } else {
                finish(.success(success()))
            }
        }
    }

    // MARK: - Resolution (exact matches only)

    private func homes(matching key: String?) throws -> [HMHome] {
        guard let key, !key.isEmpty else { return homeManager.homes }
        return [try resolveHome(key)]
    }

    private func singleHome(_ key: String?) throws -> HMHome {
        if let key, !key.isEmpty { return try resolveHome(key) }
        guard homeManager.homes.count == 1, let home = homeManager.homes.first else {
            throw ToolError("Several homes exist; pass `home`: "
                + homeManager.homes.map(\.name).joined(separator: ", "))
        }
        return home
    }

    private func resolveHome(_ key: String) throws -> HMHome {
        try ExactMatch.resolve(key, in: homeManager.homes, kind: "home") {
            Candidate(uuid: $0.uniqueIdentifier, name: $0.name)
        }
    }

    private func resolveRoom(_ key: String, in home: HMHome) throws -> HMRoom {
        try ExactMatch.resolve(key, in: [home.roomForEntireHome()] + home.rooms, kind: "room", candidate: candidate)
    }

    private func resolveZone(_ key: String, in home: HMHome) throws -> HMZone {
        try ExactMatch.resolve(key, in: home.zones, kind: "zone", candidate: candidate)
    }

    private func resolveAccessory(_ key: String, home homeKey: String?) throws -> (HMHome, HMAccessory) {
        let all = try homes(matching: homeKey).flatMap { home in home.accessories.map { (home, $0) } }
        return try ExactMatch.resolve(key, in: all, kind: "accessory") { _, accessory in
            Candidate(uuid: accessory.uniqueIdentifier, name: accessory.name,
                      serial: serialNumber(of: accessory), detail: accessory.room?.name ?? "(none)")
        }
    }

    private func candidate(_ room: HMRoom) -> Candidate {
        Candidate(uuid: room.uniqueIdentifier, name: room.name)
    }

    private func candidate(_ zone: HMZone) -> Candidate {
        Candidate(uuid: zone.uniqueIdentifier, name: zone.name)
    }

    // MARK: - Description helpers

    private func describe(_ accessory: HMAccessory, in home: HMHome, serial: String?) -> [String: Any] {
        [
            "home": home.name,
            "name": accessory.name,
            "uuid": accessory.uniqueIdentifier.uuidString,
            "room": accessory.room?.name ?? "(none)",
            "room_uuid": accessory.room?.uniqueIdentifier.uuidString ?? "",
            "category": accessory.category.localizedDescription,
            "manufacturer": accessory.manufacturer ?? "",
            "model": accessory.model ?? "",
            "serial_number": serial ?? "",
            "firmware": accessory.firmwareVersion ?? "",
            "reachable": accessory.isReachable,
            "bridged": accessory.isBridged,
            "visible_name": namedService(of: accessory)?.name ?? accessory.name
        ]
    }

    private func namedService(of accessory: HMAccessory) -> HMService? {
        let services = accessory.services.filter(\.isUserInteractive)
        return AccessoryNaming.indexOfNamedService(types: services.map(\.serviceType)).map { services[$0] }
    }

    /// HAP Serial Number characteristic (0x30). `HMCharacteristicTypeSerialNumber` is deprecated but the
    /// characteristic is still published; Home Assistant's bridge puts the entity_id in it.
    private static let serialNumberCharacteristicType = "00000030-0000-1000-8000-0026BB765291"

    private func serialCharacteristic(of accessory: HMAccessory) -> HMCharacteristic? {
        accessory.services
            .first { $0.serviceType == HMServiceTypeAccessoryInformation }?
            .characteristics
            .first { $0.characteristicType == Self.serialNumberCharacteristicType }
    }

    private func serialNumber(of accessory: HMAccessory) -> String? {
        if let cached = serialCache[accessory.uniqueIdentifier] { return cached }
        return serialCharacteristic(of: accessory)?.value as? String
    }

    private func describe(_ status: HMHomeManagerAuthorizationStatus) -> String {
        if status.contains(.authorized) { return "authorized" }
        if status.contains(.restricted) { return "restricted" }
        if status.contains(.determined) { return "denied" }
        return "not_determined"
    }

    // MARK: - HTTP responses

    private func sendJSON(_ connection: NWConnection, status: Int, object: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        send(connection, status: status, contentType: "application/json", body: body)
    }

    private func sendPlain(_ connection: NWConnection, status: Int, message: String,
                           extraHeaders: [String: String] = [:]) {
        send(connection, status: status, contentType: "text/plain; charset=utf-8",
             body: Data(message.utf8), extraHeaders: extraHeaders)
    }

    private func sendEmpty(_ connection: NWConnection, status: Int) {
        send(connection, status: status, contentType: nil, body: Data())
    }

    private func send(_ connection: NWConnection, status: Int, contentType: String?, body: Data,
                      extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(HTTPRequest.reason(for: status))\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in extraHeaders { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        print("\(stamp) \(message)")
        fflush(stdout)
    }
}

// MARK: - Supporting types

struct RPCFailure: Error {
    let code: Int
    let message: String
}

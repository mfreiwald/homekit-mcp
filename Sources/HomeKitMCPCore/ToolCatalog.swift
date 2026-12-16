import Foundation

public enum ToolCatalog {
    private static func schema(_ properties: [String: [String: Any]], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    private static let homeProperty: [String: Any] = [
        "type": "string",
        "description": "Home name or UUID. Optional when only one home exists."
    ]

    private static let readOnly: [String: Any] = ["readOnlyHint": true, "openWorldHint": false]
    private static let idempotentWrite: [String: Any] = [
        "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false
    ]

    public static let tools: [[String: Any]] = [
        [
            "name": "list_homes",
            "title": "List homes",
            "description": "List the Apple Home homes this Mac's Apple ID can see, with room and accessory counts.",
            "inputSchema": schema([:]),
            "annotations": readOnly
        ],
        [
            "name": "list_rooms",
            "title": "List rooms",
            "description": "List rooms (including the default room) with UUIDs and accessory counts.",
            "inputSchema": schema(["home": homeProperty]),
            "annotations": readOnly
        ],
        [
            "name": "list_accessories",
            "title": "List accessories",
            "description": "List accessories with room, category, manufacturer, serial_number (the Home Assistant "
                + "entity_id for HA-bridged accessories), reachability and UUID. Optional filters: exact room, "
                + "and a case-insensitive substring `query` over name, serial_number and room.",
            "inputSchema": schema([
                "home": homeProperty,
                "room": ["type": "string", "description": "Exact room name or UUID."],
                "query": ["type": "string", "description": "Substring filter over name, serial_number and room."]
            ]),
            "annotations": readOnly
        ],
        [
            "name": "set_accessory_room",
            "title": "Move accessory to room",
            "description": "Assign an accessory to a room. `accessory` must exactly match a UUID, serial_number "
                + "(HA entity_id) or full name; `room` an exact room name or UUID. Ambiguous matches are refused.",
            "inputSchema": schema([
                "accessory": ["type": "string", "description": "Accessory UUID, serial_number or exact name."],
                "room": ["type": "string", "description": "Exact room name or UUID."],
                "home": homeProperty
            ], required: ["accessory", "room"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "rename_accessory",
            "title": "Rename accessory",
            "description": "Rename an accessory in Apple Home, including the service name that the Home app and "
                + "Siri use (does not change Home Assistant). `accessory` must "
                + "exactly match a UUID, serial_number or full name.",
            "inputSchema": schema([
                "accessory": ["type": "string", "description": "Accessory UUID, serial_number or exact name."],
                "new_name": ["type": "string", "description": "New name, at most 64 characters."],
                "home": homeProperty
            ], required: ["accessory", "new_name"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "rename_room",
            "title": "Rename room",
            "description": "Rename a room in Apple Home. `room` must exactly match a room name or UUID.",
            "inputSchema": schema([
                "room": ["type": "string", "description": "Exact room name or UUID."],
                "new_name": ["type": "string", "description": "New name, at most 64 characters."],
                "home": homeProperty
            ], required: ["room", "new_name"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "add_room",
            "title": "Add room",
            "description": "Create a room in Apple Home. Returns the existing room if one with that name exists.",
            "inputSchema": schema([
                "name": ["type": "string", "description": "Room name, at most 64 characters."],
                "home": homeProperty
            ], required: ["name"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "list_zones",
            "title": "List zones",
            "description": "List zones with UUIDs and the rooms each one contains.",
            "inputSchema": schema(["home": homeProperty]),
            "annotations": readOnly
        ],
        [
            "name": "add_zone",
            "title": "Add zone",
            "description": "Create an empty zone in Apple Home. Returns the existing zone if one with that name exists.",
            "inputSchema": schema([
                "name": ["type": "string", "description": "Zone name, at most 64 characters."],
                "home": homeProperty
            ], required: ["name"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "rename_zone",
            "title": "Rename zone",
            "description": "Rename a zone in Apple Home. `zone` must exactly match a zone name or UUID.",
            "inputSchema": schema([
                "zone": ["type": "string", "description": "Exact zone name or UUID."],
                "new_name": ["type": "string", "description": "New name, at most 64 characters."],
                "home": homeProperty
            ], required: ["zone", "new_name"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "add_room_to_zone",
            "title": "Add room to zone",
            "description": "Add a room to a zone. The room keeps its accessories and any other zones. "
                + "The default room cannot be in a zone.",
            "inputSchema": schema([
                "room": ["type": "string", "description": "Exact room name or UUID."],
                "zone": ["type": "string", "description": "Exact zone name or UUID."],
                "home": homeProperty
            ], required: ["room", "zone"]),
            "annotations": idempotentWrite
        ],
        [
            "name": "remove_room_from_zone",
            "title": "Remove room from zone",
            "description": "Take a room out of a zone. Neither the room nor the zone is deleted.",
            "inputSchema": schema([
                "room": ["type": "string", "description": "Exact room name or UUID."],
                "zone": ["type": "string", "description": "Exact zone name or UUID."],
                "home": homeProperty
            ], required: ["room", "zone"]),
            "annotations": idempotentWrite
        ]
    ]
}

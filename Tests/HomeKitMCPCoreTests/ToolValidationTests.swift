@testable import HomeKitMCPCore
import XCTest

final class ToolCatalogTests: XCTestCase {
    private let readTools = ["list_homes", "list_rooms", "list_zones", "list_accessories"]
    private let writeTools = [
        "set_accessory_room", "rename_accessory", "rename_room", "add_room",
        "add_zone", "rename_zone", "add_room_to_zone", "remove_room_from_zone"
    ]

    private func tool(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(ToolCatalog.tools.first { $0["name"] as? String == name }, "missing tool \(name)")
    }

    /// The whole surface is listed here on purpose: a device-control or delete tool must not slip in.
    func testCatalogIsExactlyTheOrganisationTools() {
        let names = ToolCatalog.tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.sorted(), (readTools + writeTools).sorted())
    }

    func testReadToolsAreMarkedReadOnlyAndWriteToolsAreNot() throws {
        for (names, expected) in [(readTools, true), (writeTools, false)] {
            for name in names {
                let annotations = try XCTUnwrap(try tool(name)["annotations"] as? [String: Any])
                XCTAssertEqual(annotations["readOnlyHint"] as? Bool, expected, name)
            }
        }
    }

    func testZoneToolsRequireTheirArguments() throws {
        let expected = [
            "list_zones": [], "add_zone": ["name"], "rename_zone": ["zone", "new_name"],
            "add_room_to_zone": ["room", "zone"], "remove_room_from_zone": ["room", "zone"]
        ]
        for (name, required) in expected {
            let schema = try XCTUnwrap(try tool(name)["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["required"] as? [String], required, name)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            XCTAssertNotNil(properties["home"], name)
            for argument in required { XCTAssertNotNil(properties[argument], "\(name).\(argument)") }
        }
    }
}

final class ToolArgumentsTests: XCTestCase {
    func testBlankAndNonStringValuesCountAsMissing() {
        let args = ToolArguments(["zone": "  ", "room": 7])
        XCTAssertNil(args.string("zone"))
        XCTAssertThrowsError(try args.required("zone"))
        XCTAssertThrowsError(try args.required("room"))
    }

    func testNamesAreTrimmedAndLimitedTo64Characters() throws {
        XCTAssertEqual(try ToolArguments(["name": " Nordflügel "]).requiredName("name"), "Nordflügel")
        XCTAssertNoThrow(try ToolArguments(["name": String(repeating: "ü", count: 64)]).requiredName("name"))
        XCTAssertThrowsError(try ToolArguments(["name": String(repeating: "ü", count: 65)]).requiredName("name"))
    }
}

final class ToolOutcomeTests: XCTestCase {
    func testListIsWrappedInItems() throws {
        let result = ToolOutcome.success([["name": "Nordflügel"]]).mcpResult
        XCTAssertEqual(result["isError"] as? Bool, false)
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual((structured["items"] as? [Any])?.count, 1)
    }

    func testFailureIsAnErrorResultWithItsMessage() throws {
        let result = ToolOutcome.failure("nope").mcpResult
        XCTAssertEqual(result["isError"] as? Bool, true)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "nope")
        XCTAssertNil(result["structuredContent"])
    }
}

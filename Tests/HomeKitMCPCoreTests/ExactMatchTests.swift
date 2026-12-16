@testable import HomeKitMCPCore
import XCTest

final class ExactMatchTests: XCTestCase {
    private let lamp = Candidate(uuid: UUID(), name: "Lampe", serial: "light.alpha", detail: "Atelier")
    private let twin = Candidate(uuid: UUID(), name: "lampe", serial: "light.beta", detail: "Labor")
    private let blind = Candidate(uuid: UUID(), name: "Markise", serial: "cover.gamma")

    private func resolve(_ key: String) throws -> Candidate {
        try ExactMatch.resolve(key, in: [lamp, twin, blind], kind: "accessory") { $0 }
    }

    func testResolvesByUUIDSerialAndCaseInsensitiveName() throws {
        XCTAssertEqual(try resolve(blind.uuid.uuidString.lowercased()).uuid, blind.uuid)
        XCTAssertEqual(try resolve("light.beta").uuid, twin.uuid)
        XCTAssertEqual(try resolve("MARKISE").uuid, blind.uuid)
    }

    func testSubstringDoesNotMatch() {
        XCTAssertThrowsError(try resolve("Mark"))
        XCTAssertThrowsError(try resolve("light."))
    }

    func testAmbiguousNameIsRefusedAndListsCandidates() {
        XCTAssertThrowsError(try resolve("Lampe")) { error in
            let message = (error as? ToolError)?.message ?? ""
            XCTAssertTrue(message.contains(lamp.uuid.uuidString), message)
            XCTAssertTrue(message.contains(twin.uuid.uuidString), message)
            XCTAssertFalse(message.contains(blind.uuid.uuidString), message)
        }
    }

    func testKeyMatchingOneSerialAndAnotherNameIsRefused() {
        let named = Candidate(uuid: UUID(), name: "light.alpha")
        XCTAssertThrowsError(try ExactMatch.resolve("light.alpha", in: [lamp, named], kind: "accessory") { $0 })
    }

    func testExistingFindsNameButNeverUUID() throws {
        let zones = [blind]
        XCTAssertEqual(try ExactMatch.existing(named: "markise", in: zones, kind: "zone") { $0 }?.uuid, blind.uuid)
        XCTAssertNil(try ExactMatch.existing(named: blind.uuid.uuidString, in: zones, kind: "zone") { $0 })
        XCTAssertNil(try ExactMatch.existing(named: "Mark", in: zones, kind: "zone") { $0 })
    }

    func testExistingRefusesDuplicates() {
        XCTAssertThrowsError(try ExactMatch.existing(named: "Lampe", in: [lamp, twin], kind: "zone") { $0 })
    }
}

final class ZoneRulesTests: XCTestCase {
    private let room = UUID(), other = UUID(), defaultRoom = UUID()

    func testAddingIsNeededOnlyWhenRoomIsNotAMember() throws {
        XCTAssertTrue(try ZoneRules.needsAdd(room: room, members: [other], defaultRoom: defaultRoom))
        XCTAssertFalse(try ZoneRules.needsAdd(room: room, members: [other, room], defaultRoom: defaultRoom))
    }

    func testDefaultRoomCannotJoinAZone() {
        XCTAssertThrowsError(try ZoneRules.needsAdd(room: defaultRoom, members: [], defaultRoom: defaultRoom))
    }

    func testRemovingIsNeededOnlyForMembers() {
        XCTAssertTrue(ZoneRules.needsRemove(room: room, members: [room]))
        XCTAssertFalse(ZoneRules.needsRemove(room: room, members: [other]))
    }
}

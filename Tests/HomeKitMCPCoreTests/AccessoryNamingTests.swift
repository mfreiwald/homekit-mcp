@testable import HomeKitMCPCore
import XCTest

final class AccessoryNamingTests: XCTestCase {
    private let light = "00000043-0000-1000-8000-0026BB765291"
    private let outlet = "00000047-0000-1000-8000-0026BB765291"
    private let battery = "00000096-0000-1000-8000-0026BB765291"

    func testTheOnlyServiceTakesTheAccessoryName() {
        XCTAssertEqual(AccessoryNaming.indexOfNamedService(types: [light]), 0)
    }

    func testBatteryDoesNotCount() {
        XCTAssertEqual(AccessoryNaming.indexOfNamedService(types: [battery, light]), 1)
        XCTAssertNil(AccessoryNaming.indexOfNamedService(types: [battery]))
    }

    func testSeveralServicesKeepTheirOwnNames() {
        XCTAssertNil(AccessoryNaming.indexOfNamedService(types: [outlet, outlet]))
        XCTAssertNil(AccessoryNaming.indexOfNamedService(types: []))
    }
}

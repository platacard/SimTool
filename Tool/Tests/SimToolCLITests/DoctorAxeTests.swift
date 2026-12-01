import Foundation
import XCTest
@testable import SimToolCLI
import SimToolCore

/// `simtool doctor`'s AXe rows: SimTool expects AXe 2, which a physical
/// device needs; a simulator still works with 1.x.
final class DoctorAxeTests: XCTestCase {
    private func at(_ path: String, _ source: AxeClient.Location.Source) -> AxeClient.Location {
        AxeClient.Location(url: URL(fileURLWithPath: path), source: source)
    }

    func testSimToolsOwnAXeIsNamedAsSuch() {
        let check = Doctor.axeCheck(at("/opt/homebrew/Cellar/simtool/1.3.0/libexec/axe/axe", .bundled), version: AxeVersion("2.2.0-simtool.1"))
        XCTAssertTrue(check.available)
        XCTAssertNil(check.status)
        XCTAssertEqual(check.detail, "AXe 2.2.0 at /opt/homebrew/Cellar/simtool/1.3.0/libexec/axe/axe (SimTool's own)")
    }

    func testAXeTwoInPathIsAvailable() {
        let check = Doctor.axeCheck(at("/opt/homebrew/bin/axe", .path), version: AxeVersion("v2.2.0"))
        XCTAssertTrue(check.available)
        XCTAssertEqual(check.detail, "AXe 2.2.0 at /opt/homebrew/bin/axe (PATH)")
        XCTAssertEqual(Doctor.axeCheck(at("/tmp/axe", .environment), version: AxeVersion("v2.2.0")).detail, "AXe 2.2.0 at /tmp/axe (SIMTOOL_AXE)")
    }

    func testAXeOneIsOutdatedWithTheUpgrade() {
        let check = Doctor.axeCheck(at("/opt/homebrew/bin/axe", .path), version: AxeVersion("1.8.0"))
        XCTAssertFalse(check.available)
        XCTAssertEqual(check.status, "outdated")
        XCTAssertTrue(check.detail.contains("brew upgrade axe"))
    }

    func testNoAXeSaysWhereToGetIt() {
        let check = Doctor.axeCheck(nil, version: nil)
        XCTAssertFalse(check.available)
        XCTAssertTrue(check.detail.contains("Scripts/build-axe.sh"))
        XCTAssertTrue(check.detail.contains("brew install axe"))
    }

    func testThePairedDevicesAreOneLine() {
        let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")
        let check = Doctor.physicalDevicesCheck([device])
        XCTAssertEqual(check.status, "1 paired")
        XCTAssertTrue(check.detail.hasPrefix("Test iPhone (iPhone Air, Connected)."))
        XCTAssertEqual(Doctor.physicalDevicesCheck([]).status, "none")
    }

    func testServeNamesAPhysicalDeviceAsOne() {
        let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")
        XCTAssertTrue(deviceLine(device).hasPrefix("Test iPhone · iPhone Air — a physical device, through AXe"))
        XCTAssertEqual(deviceLine(SimulatorDevice(udid: "U", name: "iPhone 17 Pro", runtime: "r", state: "Booted", isAvailable: true)), "iPhone 17 Pro")
    }
}

import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// `device_slim`, `serve --slim` and the server's route share one rule set;
/// these run it against a shut-down simulator, which only writes a file.
final class SlimOperationsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SlimOperationsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func simulator(state: String = "Shutdown", runtime: String = "com.apple.CoreSimulator.SimRuntime.iOS-26-4") -> SimulatorDevice {
        SimulatorDevice(udid: "SLIM-TEST-\(UUID().uuidString)", name: "iPhone 17", runtime: runtime, state: state, isAvailable: true)
    }

    // MARK: - the modes

    func testStatusChangesNothingSoItTakesNothingElse() throws {
        XCTAssertNoThrow(try DeviceSlimRequest(device: nil, status: true))
        XCTAssertThrowsError(try DeviceSlimRequest(device: nil, keep: ["store"], status: true))
        XCTAssertThrowsError(try DeviceSlimRequest(device: nil, all: true, status: true))
        XCTAssertThrowsError(try DeviceSlimRequest(device: nil, off: true, status: true))
    }

    func testOffBringsEverythingBackSoItTakesNoAllOrKeep() throws {
        XCTAssertNoThrow(try DeviceSlimRequest(device: nil, off: true))
        XCTAssertThrowsError(try DeviceSlimRequest(device: nil, all: true, off: true))
        XCTAssertThrowsError(try DeviceSlimRequest(device: nil, keep: ["widgets"], off: true))
        XCTAssertNoThrow(try DeviceSlimRequest(device: nil, keep: ["widgets"], all: true), "all with a keep is all but those")
    }

    func testARequestOnTheWireIsCheckedAsTheOneInProcessIs() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(SimulatorSlimRequest.self, from: Data("{}".utf8)), SimulatorSlimRequest())
        XCTAssertEqual(try decoder.decode(SimulatorSlimRequest.self, from: Data(#"{"keep":["siri"],"all":true}"#.utf8)).keep, ["siri"])
        XCTAssertThrowsError(try decoder.decode(SimulatorSlimRequest.self, from: Data(#"{"off":true,"all":true}"#.utf8)))
        XCTAssertThrowsError(try decoder.decode(SimulatorSlimRequest.self, from: Data(#"{"status":true,"keep":["siri"]}"#.utf8)))
    }

    // MARK: - applying, on a simulator that is off

    func testASimulatorThatIsOffIsWrittenSlimForItsNextBoot() async throws {
        let device = simulator()
        let payload = try await SimulatorSlimming.apply(SimulatorSlimRequest(), device: device, reboot: true, overridesRoot: root)
        XCTAssertGreaterThan(payload.servicesOff, 0)
        XCTAssertFalse(payload.rebooted)
        XCTAssertNil(payload.verified, "nothing to read back until it boots")
        XCTAssertNil(payload.fromNextBoot, "it is off, not running")
        let url = SimulatorSlimming.overridesURL(udid: device.udid, root: root)
        XCTAssertEqual(try SimulatorSlimming.writtenOff(at: url).count, payload.servicesOff)
        XCTAssertEqual(payload.overrides, url.path)

        // The defaults keep what apps under test reach for; all turns off the whole catalog.
        let all = try await SimulatorSlimming.apply(SimulatorSlimRequest(all: true), device: device, reboot: true, overridesRoot: root)
        XCTAssertGreaterThan(all.servicesOff, payload.servicesOff)

        let status = try await SimulatorSlimming.apply(SimulatorSlimRequest(status: true), device: device, reboot: true, overridesRoot: root)
        XCTAssertEqual(status.servicesOff, all.servicesOff, "a shut-down simulator reports the list on the host")

        let off = try await SimulatorSlimming.apply(SimulatorSlimRequest(off: true), device: device, reboot: true, overridesRoot: root)
        XCTAssertEqual(off.servicesOff, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "an empty list leaves no file")
    }

    func testAKeptServiceStaysOn() async throws {
        let device = simulator()
        let slim = try await SimulatorSlimming.apply(SimulatorSlimRequest(), device: device, reboot: false, overridesRoot: root)
        let kept = try await SimulatorSlimming.apply(SimulatorSlimRequest(keep: ["widgets", "siri"]), device: device, reboot: false, overridesRoot: root)
        XCTAssertLessThan(kept.servicesOff, slim.servicesOff)
        XCTAssertTrue(kept.categoriesOn.contains("widgets") || kept.categoriesPartly.contains("widgets"))
        XCTAssertThrowsError(try SimulatorSlimming.labelsToTurnOff(keep: ["not-a-service"]))
    }

    func testARuntimeThatForgetsTheListIsRefused() async {
        let old = simulator(runtime: "com.apple.CoreSimulator.SimRuntime.iOS-17-5")
        do {
            _ = try await SimulatorSlimming.apply(SimulatorSlimRequest(), device: old, reboot: true, overridesRoot: root)
            XCTFail("written for a runtime that forgets it")
        } catch {
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("18.5"), "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: SimulatorSlimming.overridesURL(udid: old.udid, root: root).path))
    }

    func testAPhysicalDeviceIsNotSlimmed() async {
        let phone = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical)
        do {
            _ = try await SimulatorSlimming.apply(SimulatorSlimRequest(), device: phone, reboot: true, overridesRoot: root)
            XCTFail("slimmed a phone")
        } catch {
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("physical"), "\(error)")
        }
    }

    // MARK: - what a mismatch says

    func testAReadBackThatDiffersIsAProblemWithTheCountOfServices() {
        let device = simulator()
        let url = SimulatorSlimming.overridesURL(udid: device.udid, root: root)
        let bad = SimulatorSlimming.payload(device, off: ["com.apple.chronod"], url: url, rebooted: true, verified: false, mismatched: ["com.apple.chronod", "com.apple.PosterBoard"])
        XCTAssertEqual(SlimOperations.problem(with: bad), "iPhone 17 does not report 2 of the services as written — its runtime may not read the list")
        let good = SimulatorSlimming.payload(device, off: [], url: url, rebooted: true, verified: true, mismatched: nil)
        XCTAssertNil(SlimOperations.problem(with: good))
        let unread = SimulatorSlimming.payload(device, off: [], url: url, rebooted: false, verified: nil, mismatched: nil)
        XCTAssertNil(SlimOperations.problem(with: unread))
    }

    func testThePayloadKeepsItsShapeAndSaysFromNextBootOnlyWhenItIs() throws {
        let device = simulator()
        let url = SimulatorSlimming.overridesURL(udid: device.udid, root: root)
        let plain = try JSONSerialization.jsonObject(with: JSON.compactEncoder.encode(SimulatorSlimming.payload(device, off: [], url: url, rebooted: false, verified: nil, mismatched: nil))) as? [String: Any]
        XCTAssertEqual(Set(Array(plain?.keys ?? [String: Any]().keys)), ["udid", "name", "servicesOff", "categoriesOff", "categoriesPartly", "categoriesOn", "rebooted", "overrides"])
        let pending = try JSONSerialization.jsonObject(with: JSON.compactEncoder.encode(SimulatorSlimming.payload(device, off: [], url: url, rebooted: false, verified: nil, mismatched: nil, fromNextBoot: true))) as? [String: Any]
        XCTAssertEqual(pending?["fromNextBoot"] as? Bool, true)
    }

    // MARK: - serve's options

    func testServesSlimOptionsImplyEachOtherAndCarryToADetachedChild() throws {
        XCTAssertNil(try SlimFlags().request())
        XCTAssertEqual(try SlimFlags(slim: true).request(), SimulatorSlimRequest())
        XCTAssertEqual(try SlimFlags(keep: ["store"]).request(), SimulatorSlimRequest(keep: ["store"]), "--slim-keep implies --slim")
        XCTAssertEqual(try SlimFlags(all: true).request(), SimulatorSlimRequest(all: true), "--slim-all implies --slim")
        XCTAssertThrowsError(try SlimFlags(keep: ["not-a-service"]).request(), "a bad name fails before a simulator boots")

        let flags = SlimFlags(slim: true, keep: ["widgets", "siri"], all: true)
        XCTAssertEqual(flags.arguments, ["--slim", "--slim-keep", "widgets", "--slim-keep", "siri", "--slim-all"])
        let child = detachedServerArguments(parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200), sessionId: "s", app: nil, verbose: false, reclaimPort: true, config: nil, slim: flags)
        XCTAssertEqual(Array(child.suffix(flags.arguments.count)), flags.arguments)
        let plain = detachedServerArguments(parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200), sessionId: "s", app: nil, verbose: false, reclaimPort: true, config: nil)
        XCTAssertFalse(plain.contains { $0.hasPrefix("--slim") }, "no slimming unless asked")
    }
}

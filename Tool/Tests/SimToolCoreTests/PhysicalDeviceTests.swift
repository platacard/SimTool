import XCTest
@testable import SimToolCore

final class AxeClientTests: XCTestCase {
    func testReadsTheVersionEachReleaseLinePrints() {
        XCTAssertEqual(AxeVersion("v2.2.0"), AxeVersion(major: 2, minor: 2, patch: 0))
        XCTAssertEqual(AxeVersion("1.8.0\n"), AxeVersion(major: 1, minor: 8, patch: 0))
        XCTAssertEqual(AxeVersion("2.1"), AxeVersion(major: 2, minor: 1))
        XCTAssertNil(AxeVersion("axe"))
    }

    func testTwoIsTheSupportedRelease() {
        XCTAssertLessThan(AxeVersion("1.8.0")!, AxeVersion.supported)
        XCTAssertGreaterThanOrEqual(AxeVersion("v2.0.4")!, AxeVersion.supported)
        XCTAssertGreaterThanOrEqual(AxeVersion("v2.2.0")!, AxeVersion.supported)
    }

    func testReadsTheResultOfAJSONEnvelope() throws {
        let json = #"{"command":"screenshot","data":{"result":{"path":"/tmp/s.png","pixelHeight":2622,"pixelWidth":1206}},"didError":false,"nextSteps":[],"schema":"axe.output.command-result","schemaVersion":"1"}"#
        let envelope = try AxeClient.envelope(Data(json.utf8))
        XCTAssertNil(envelope.failure)
        XCTAssertEqual(envelope.result?.objectValue?["pixelWidth"]?.doubleValue, 1206)
    }

    func testReadsTheTypedFailureOfAJSONEnvelope() throws {
        let json = #"{"command":"button","data":{},"didError":true,"error":{"code":"targetNotFound","message":"No simulator has UDID NOPE. Run axe list-simulators to see the available simulators."},"nextSteps":[],"schema":"axe.output.command-result","schemaVersion":"1"}"#
        let envelope = try AxeClient.envelope(Data(json.utf8))
        XCTAssertEqual(envelope.failure?.code, "targetNotFound")
        XCTAssertEqual(envelope.failure?.message, "No simulator has UDID NOPE. Run axe list-simulators to see the available simulators.")
    }

    // AXe 2 prints `Error: <sentence>`, and for a bad argument the usage below it.
    func testAFailureIsAXesSentenceWithoutPrefixOrUsage() {
        let stderr = """
        Error: The value 'bogus' is invalid for '<button-type>'. Please provide one of 'apple-pay', 'home', 'lock', 'side-button' or 'siri'.
        Help:  <button-type>  Button to press.
        Usage: axe button <button-type> --udid <udid>
          See 'axe button --help' for more information.
        """
        XCTAssertEqual(AxeClient.message(fromStderr: stderr), "The value 'bogus' is invalid for '<button-type>'. Please provide one of 'apple-pay', 'home', 'lock', 'side-button' or 'siri'.")
        XCTAssertEqual(AxeClient.message(fromStderr: "something broke\n"), "something broke")
        XCTAssertNil(AxeClient.message(fromStderr: "\n"))
    }

    func testSimToolsOwnAXeReportsItsReleaseAndPatches() {
        XCTAssertEqual(AxeVersion("2.2.0-simtool.1"), AxeVersion(major: 2, minor: 2, patch: 0))
    }

    func testTheAXeNamedComesFirstThenSimToolsOwnThenPath() async throws {
        let simtool = URL(fileURLWithPath: "/opt/simtool/bin/simtool")
        let own = "/opt/simtool/libexec/axe/axe"
        let everywhere: @Sendable (String) -> Bool = { _ in true }
        let named = try await AxeClient.locate(environment: ["SIMTOOL_AXE": "/tmp/axe"], executable: simtool, isExecutable: everywhere, searchPath: { "/opt/homebrew/bin/axe" })
        XCTAssertEqual(named, AxeClient.Location(url: URL(fileURLWithPath: "/tmp/axe"), source: .environment))
        let bundled = try await AxeClient.locate(environment: [:], executable: simtool, isExecutable: { $0 == own }, searchPath: { "/opt/homebrew/bin/axe" })
        XCTAssertEqual(bundled, AxeClient.Location(url: URL(fileURLWithPath: own), source: .bundled))
        let inPath = try await AxeClient.locate(environment: [:], executable: simtool, isExecutable: { _ in false }, searchPath: { "/opt/homebrew/bin/axe" })
        XCTAssertEqual(inPath.source, .path)
        do {
            _ = try await AxeClient.locate(environment: [:], executable: simtool, isExecutable: { _ in false }, searchPath: { nil })
            XCTFail("no AXe anywhere")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Scripts/build-axe.sh"))
        }
        do {
            _ = try await AxeClient.locate(environment: ["SIMTOOL_AXE": "/nowhere/axe"], executable: simtool, isExecutable: { $0 == own }, searchPath: { nil })
            XCTFail("a SIMTOOL_AXE that is no AXe is said, not passed over")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("/nowhere/axe"))
        }
    }

    func testSimToolsOwnAXeIsFoundFromTheLinkHomebrewMakes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-axe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let keg = root.appendingPathComponent("Cellar/simtool/1.3.0")
        try FileManager.default.createDirectory(at: keg.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keg.appendingPathComponent("libexec/axe"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: keg.appendingPathComponent("bin/simtool").path, contents: Data())
        FileManager.default.createFile(atPath: keg.appendingPathComponent("libexec/axe/axe").path, contents: Data())
        let link = root.appendingPathComponent("bin/simtool")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: keg.appendingPathComponent("bin/simtool"))
        XCTAssertEqual(AxeClient.bundledURL(executable: link).standardizedFileURL.path,
                       keg.appendingPathComponent("libexec/axe/axe").resolvingSymlinksInPath().standardizedFileURL.path)
    }
}

final class PhysicalDevicesTests: XCTestCase {
    func testTellsAHardwareUDIDFromASimulatorsUUID() {
        XCTAssertTrue(PhysicalDevices.isHardwareUDID("00008150-000A1B2C3D4E5F60"))
        XCTAssertTrue(PhysicalDevices.isHardwareUDID("0123456789abcdef0123456789abcdef01234567"))
        XCTAssertFalse(PhysicalDevices.isHardwareUDID("B8DFA1A1-8E8E-45EB-A96E-1C502F58EF59"))
        XCTAssertFalse(PhysicalDevices.isHardwareUDID("booted"))
        XCTAssertFalse(PhysicalDevices.isHardwareUDID("iPhone 17 Pro"))
    }

    func testASimulatorIsDrivenAsADeviceOnlyWhenTheEnvironmentNamesIt() {
        let simulator = "B8DFA1A1-8E8E-45EB-A96E-1C502F58EF59"
        XCTAssertFalse(PhysicalDevices.isPhysical(udid: simulator, environment: [:]))
        XCTAssertTrue(PhysicalDevices.isPhysical(udid: simulator, environment: [PhysicalDevices.axeDrivenEnvironmentKey: "OTHER, b8dfa1a1-8e8e-45eb-a96e-1c502f58ef59"]))
        XCTAssertTrue(PhysicalDevices.isPhysical(udid: "00008150-000A1B2C3D4E5F60", environment: [:]))
    }

    // Recorded from `axe --output json list-devices` (AXe 2.2.0), names replaced.
    let listing = #"""
    {"command":"list-devices","data":{"result":{"devices":[
      {"checks":[{"id":"notPaired","status":"ready"},{"id":"developerModeDisabled","status":"ready"},{"id":"deviceNotConnected","message":"CoreDevice has no active connection. Run axe doctor to connect and check.","status":"unchecked"},{"id":"deviceLocked","message":"Run axe doctor to check the lock state.","status":"unchecked"}],"model":"iPad Pro 13-inch (M4)","name":"Test iPad","osVersion":"27.2.1","transport":"localNetwork","udid":"00008132-0011223344556677"},
      {"checks":[{"id":"notPaired","status":"ready"},{"id":"developerModeDisabled","status":"blocked","message":"Turn on Developer Mode."}],"model":"iPhone Air","name":"Tester’s iPhone Air","osVersion":"27.2.1","transport":"usb","udid":"00008150-000A1B2C3D4E5F60"}
    ]}},"didError":false,"nextSteps":[],"schema":"axe.output.command-result","schemaVersion":"1"}
    """#

    func testListsTheDevicesAXeReports() throws {
        let devices = PhysicalDevices.parseDevices(try AxeClient.envelope(Data(listing.utf8)).result)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0].name, "Test iPad")
        XCTAssertEqual(devices[0].runtime, "iPadOS 27.2.1")
        XCTAssertEqual(devices[0].state, "Paired", "its connection is not checked yet")
        XCTAssertEqual(devices[0].kind, .physical)
        XCTAssertTrue(devices[0].isPhysical)
        XCTAssertEqual(devices[0].transport, "localNetwork")
        XCTAssertEqual(devices[1].runtime, "iOS 27.2.1")
        XCTAssertEqual(devices[1].model, "iPhone Air")
        XCTAssertEqual(devices[1].state, "Not ready (developerModeDisabled)")
    }

    func testSelectsADeviceByUDIDOrByAnyPartOfItsName() throws {
        let devices = PhysicalDevices.parseDevices(try AxeClient.envelope(Data(listing.utf8)).result)
        XCTAssertEqual(PhysicalDevices.select("00008150-000a1b2c3d4e5f60", from: devices)?.name, "Tester’s iPhone Air")
        XCTAssertEqual(PhysicalDevices.select("Tester's iPhone", from: devices)?.udid, "00008150-000A1B2C3D4E5F60")
        XCTAssertEqual(PhysicalDevices.select("ipad", from: devices)?.udid, "00008132-0011223344556677")
        XCTAssertNil(PhysicalDevices.select("Test", from: devices), "two devices carry it: no guess")
        XCTAssertNil(PhysicalDevices.select("Pixel", from: devices))
    }

    func testAPhysicalDeviceRefusesWhatOnlyASimulatorDoes() {
        let message = PhysicalDevices.unsupported("Paste", device: "Tester’s iPhone Air").message
        XCTAssertTrue(message.hasPrefix("Paste works on a simulator only: Tester’s iPhone Air is a physical device."))
        XCTAssertTrue(message.contains("through AXe"))
    }

    func testTheDeviceKeepsItsKindInJSONAndASimulatorStaysAsItWas() throws {
        let simulator = SimulatorDevice(udid: "U", name: "iPhone", runtime: "r", state: "Booted", isAvailable: true)
        XCTAssertFalse(try JSON.string(simulator).contains("kind"))
        let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")
        let decoded = try JSON.decoder.decode(SimulatorDevice.self, from: JSON.data(device))
        XCTAssertEqual(decoded, device)
        XCTAssertTrue(decoded.isPhysical)
    }
}

final class PhysicalDisplayTests: XCTestCase {
    /// `devicectl device info displays --json-output`, an iPhone held upright.
    func displays(native: String = "rot0", current: String = "rot0", size: [Int] = [1206, 2622], scale: Int = 3) -> Data {
        Data("""
        {"info":{"outcome":"success"},"result":{"backlightState":"activeOn","displays":[
          {"bounds":[[0,0],[\(size[0]),\(size[1])]],"currentOrientation":"\(current)","displayId":1,"name":"LCD","nativeOrientation":"\(native)",
           "nativeSize":[\(size[0]),\(size[1])],"pointScale":\(scale),"primary":true,"uniqueId":"D6CEDBCF"}
        ],"orientation":{"currentDeviceNonFlatOrientation":"portrait","currentDeviceOrientation":"unknown","currentDeviceOrientationLocked":false}}}
        """.utf8)
    }

    func testAnUprightPhoneIsItsPanelInPoints() throws {
        let display = try PhysicalDisplay(devicectlJSON: displays())
        XCTAssertEqual(display.points, SimulatorScreenSize(width: 402, height: 874, scale: 3))
        XCTAssertEqual(display.frameRotation, 0)
        XCTAssertFalse(display.isLandscape)
    }

    func testAPhoneTurnedOnItsSideSwapsThePointsAndTurnsItsPicture() throws {
        let display = try PhysicalDisplay(devicectlJSON: displays(current: "rot90"))
        XCTAssertEqual(display.points, SimulatorScreenSize(width: 874, height: 402, scale: 3))
        XCTAssertEqual(display.frameRotation, 90)
        XCTAssertTrue(display.isLandscape)
    }

    // An iPad Pro's panel is mounted turned: held upright, its interface is turned 270° on it.
    func testAPanelMountedTurnedIsReadUpright() throws {
        let display = try PhysicalDisplay(devicectlJSON: displays(native: "rot270", current: "rot90", size: [2752, 2064], scale: 2))
        XCTAssertEqual(display.interfaceRotation, 0)
        XCTAssertEqual(display.points, SimulatorScreenSize(width: 1032, height: 1376, scale: 2))
        XCTAssertEqual(display.frameRotation, 90)
    }

    func testAReportWithoutAScreenIsAnError() {
        XCTAssertThrowsError(try PhysicalDisplay(devicectlJSON: Data(#"{"result":{"displays":[]}}"#.utf8)))
    }
}

final class PhysicalDeviceInputTests: XCTestCase {
    let point = TouchPoint(x: 100, y: 200)
    let screen = SimulatorScreenSize(width: 402, height: 874, scale: 3)

    func testATapIsAXesTap() {
        XCTAssertEqual(PhysicalDeviceInput.arguments(for: .tap(at: point)), ["tap", "-x", "100", "-y", "200"])
    }

    func testALongPressHoldsTheTap() {
        XCTAssertEqual(PhysicalDeviceInput.arguments(for: .longPress(at: TouchPoint(x: 10.25, y: 20), duration: 1.5)), ["tap", "-x", "10.3", "-y", "20", "--hold", "1.50"])
    }

    func testAFlingIsASwipeLiftedInMotion() {
        let stroke = TouchStroke.fling(from: TouchPoint(x: 200, y: 600), to: TouchPoint(x: 200, y: 400), velocity: 1000)
        XCTAssertEqual(PhysicalDeviceInput.arguments(for: stroke), ["swipe", "--start-x", "200", "--start-y", "600", "--end-x", "200", "--end-y", "400", "--duration", "0.20"])
    }

    // A scroll rests before lifting so the content stays: AXe's drag rests at both ends.
    func testAScrollThatRestsIsADragWithoutAPress() {
        let stroke = TouchStroke.scroll(from: TouchPoint(x: 200, y: 600), to: TouchPoint(x: 200, y: 300), velocity: 600)
        XCTAssertEqual(PhysicalDeviceInput.arguments(for: stroke), ["drag", "--start-x", "200", "--start-y", "600", "--end-x", "200", "--end-y", "300", "--hold", "0.05", "--duration", "0.50"])
    }

    func testADragPressesUntilTheItemLifts() {
        let stroke = TouchStroke.drag(from: TouchPoint(x: 50, y: 300), to: TouchPoint(x: 50, y: 600))
        XCTAssertEqual(PhysicalDeviceInput.arguments(for: stroke), ["drag", "--start-x", "50", "--start-y", "300", "--end-x", "50", "--end-y", "600", "--hold", "0.80", "--duration", "1.00"])
    }

    func testAFingerThatBarelyMovedIsATapOrALongPress() {
        XCTAssertEqual(PhysicalDeviceInput.liveGesture([(point, 0), (TouchPoint(x: 103, y: 202), 0.1)], screen: screen), ["tap", "-x", "100", "-y", "200"])
        XCTAssertEqual(PhysicalDeviceInput.liveGesture([(point, 0), (point, 0.8)], screen: screen), ["tap", "-x", "100", "-y", "200", "--hold", "0.80"])
    }

    func testAFingerThatRestedBeforeMovingIsADrag() {
        let samples: [(point: TouchPoint, time: Double)] = [(point, 0), (point, 0.6), (TouchPoint(x: 100, y: 260), 0.8), (TouchPoint(x: 100, y: 400), 1.1)]
        XCTAssertEqual(PhysicalDeviceInput.liveGesture(samples, screen: screen)?.prefix(1), ["drag"])
        XCTAssertEqual(PhysicalDeviceInput.liveGesture(samples, screen: screen)?.suffix(4), ["--hold", "0.60", "--duration", "0.50"])
    }

    /// A slow scroll then a flick: 300 points over a second, 200 more in a tenth.
    private var slowThenFlicked: [(point: TouchPoint, time: Double)] {
        var samples: [(point: TouchPoint, time: Double)] = []
        for index in 0...60 { samples.append((TouchPoint(x: 200, y: 800 - Double(index) * 5), Double(index) / 60)) }
        for index in 1...6 { samples.append((TouchPoint(x: 200, y: 500 - Double(index) * 200 / 6), 1 + Double(index) / 60)) }
        return samples
    }

    func testAFingerLiftedInMotionIsASwipeAtTheSpeedItLifted() {
        // Down to lift in a straight line, at the flick's 2000 points a second: a
        // quarter of a second, not the 1.1 the finger took.
        XCTAssertEqual(PhysicalDeviceInput.liveGesture(slowThenFlicked, screen: screen),
                       ["swipe", "--start-x", "200", "--start-y", "800", "--end-x", "200", "--end-y", "300", "--duration", "0.25"])
        XCTAssertEqual(PhysicalDeviceInput.liftSpeed(slowThenFlicked), 2000, accuracy: 1)
    }

    func testASwipeStaysOnTheScreen() {
        let samples: [(point: TouchPoint, time: Double)] = [(TouchPoint(x: 200, y: 400), 0), (TouchPoint(x: 300, y: 200), 0.1), (TouchPoint(x: 500, y: -20), 0.2)]
        XCTAssertEqual(PhysicalDeviceInput.liveGesture(samples, screen: screen)?.prefix(9),
                       ["swipe", "--start-x", "200", "--start-y", "400", "--end-x", "401.5", "--end-y", "0.5"])
    }

    func testAFingerThatCameToRestIsDrawnThroughItsPointsQuicklyAndKeptStill() throws {
        // 600 points in two seconds, then still for a quarter of one before it lifts.
        var samples: [(point: TouchPoint, time: Double)] = []
        for index in 0...300 { samples.append((TouchPoint(x: 200, y: 800 - Double(index) * 2), Double(index) / 150)) }
        samples.append((TouchPoint(x: 200, y: 200), 2.25))
        XCTAssertEqual(PhysicalDeviceInput.liftSpeed(samples), 0)
        let args = try XCTUnwrap(PhysicalDeviceInput.liveGesture(samples, screen: screen))
        XCTAssertEqual(args.first, "draw")
        // 600 points of path and 120 of still steps at 1000 points a second, not 2.25 s.
        XCTAssertEqual(Array(args.suffix(2)), ["--duration", "0.72"])
        let points = Array(args.dropFirst().dropLast(2))
        XCTAssertLessThanOrEqual(points.count, 200 + 120)
        XCTAssertEqual(points.first, "200,800")
        let path = points.dropLast(120)
        XCTAssertEqual(path.last, "200,200")
        XCTAssertEqual(Set(points.suffix(120)), ["201,200", "200,200"], "a point across the way and back")
        XCTAssertEqual(points.last, "200,200", "lifts where the finger stopped")
    }

    func testTheStillStepsStayOnTheScreen() {
        let end = TouchPoint(x: 401.5, y: 300)
        let tail = PhysicalDeviceInput.stillTail(after: [TouchPoint(x: 401.5, y: 500), end], screen: screen)
        XCTAssertEqual(tail.count, 120)
        XCTAssertEqual(tail.first, TouchPoint(x: 400.5, y: 300), "turned back inside")
        XCTAssertEqual(tail.last, end)
    }

    func testAShortStrokeThatCameToRestStillStops() {
        let samples: [(point: TouchPoint, time: Double)] = [(point, 0), (TouchPoint(x: 100, y: 230), 0.02), (TouchPoint(x: 100, y: 230), 0.09)]
        XCTAssertLessThan(PhysicalDeviceInput.liftSpeed(samples), PhysicalDeviceInput.flingSpeed)
        XCTAssertEqual(PhysicalDeviceInput.liveGesture(samples, screen: screen)?.suffix(2), ["--duration", "0.15"])
    }

    func testTextIsCutIntoPiecesADeviceTakesBetweenCharacters() {
        let text = String(repeating: "a", count: 255) + "é" + "bc"
        let pieces = PhysicalDeviceInput.chunks(text, maxBytes: 256)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces[0].utf8.count, 255)
        XCTAssertEqual(pieces[1], "ébc")
        XCTAssertEqual(pieces.joined(), text)
        XCTAssertEqual(PhysicalDeviceInput.chunks("", maxBytes: 256), [])
    }

    func testAnOrientationIsReachedInTheFewestQuarterTurns() {
        XCTAssertEqual(PhysicalDeviceInput.quarterTurns(from: .portrait, to: .landscapeLeft), ["left"])
        XCTAssertEqual(PhysicalDeviceInput.quarterTurns(from: .portrait, to: .landscapeRight), ["right"])
        XCTAssertEqual(PhysicalDeviceInput.quarterTurns(from: .portrait, to: .portraitUpsideDown), ["left", "left"])
        XCTAssertEqual(PhysicalDeviceInput.quarterTurns(from: .landscapeLeft, to: .landscapeLeft), [])
    }

    // AXe's rotate answers on a device that stayed upright: only the screen says it turned.
    func testATurnCountsOnlyWhenTheScreenTurned() {
        let upright = PhysicalDisplay(nativeWidth: 1260, nativeHeight: 2736, scale: 3)
        let sideways = PhysicalDisplay(nativeWidth: 1260, nativeHeight: 2736, scale: 3, currentOrientation: 90)
        XCTAssertTrue(PhysicalDeviceInput.turned(from: upright, to: sideways, toward: .landscapeLeft))
        XCTAssertFalse(PhysicalDeviceInput.turned(from: upright, to: upright, toward: .landscapeLeft))
        XCTAssertFalse(PhysicalDeviceInput.turned(from: sideways, to: sideways, toward: .landscapeRight), "still the same landscape")
        XCTAssertTrue(PhysicalDeviceInput.turned(from: sideways, to: upright, toward: .portrait))
        XCTAssertTrue(PhysicalDeviceInput.notTurned(.landscapeLeft, screen: upright).hasPrefix("The device did not turn landscape left: its screen stays portrait."))
    }

    func testALaunchOnADeviceCarriesItsVariablesArgumentsAndLink() throws {
        let args = PhysicalDeviceApps.launchArguments(
            bundleId: "com.example.app",
            deviceUDID: "00008150-000A1B2C3D4E5F60",
            arguments: ["-Environment", "stable"],
            environment: ["SIMTOOL_SERVER_URL": "https://mac.local:3200", "SIMTOOL_NETWORK_LOGGER": "1"],
            url: "example://home",
            console: true
        )
        XCTAssertEqual(Array(args.prefix(8)), ["devicectl", "device", "process", "launch", "--device", "00008150-000A1B2C3D4E5F60", "--terminate-existing", "--console"])
        let json = try XCTUnwrap(args.firstIndex(of: "--environment-variables").map { args[$0 + 1] })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String], ["SIMTOOL_SERVER_URL": "https://mac.local:3200", "SIMTOOL_NETWORK_LOGGER": "1"])
        XCTAssertEqual(Array(args.suffix(5)), ["example://home", "com.example.app", "--", "-Environment", "stable"])
        XCTAssertEqual(PhysicalDeviceApps.launchArguments(bundleId: "a.b", deviceUDID: "U").suffix(2), ["--terminate-existing", "a.b"])
    }

    func testAnUnreachableDeviceIsToldWhatToCheck() {
        let advice = PhysicalDeviceInput.advice(for: AxeFailure(code: "deviceNotConnected", message: "CoreDevice has no active connection."), deviceUDID: "00008150-000A1B2C3D4E5F60")
        XCTAssertEqual(advice, "CoreDevice has no active connection. `simtool axe doctor --udid 00008150-000A1B2C3D4E5F60` checks pairing, Developer Mode, the connection and the lock.")
        XCTAssertEqual(PhysicalDeviceInput.advice(for: AxeFailure(code: "deviceLocked", message: "The device is locked."), deviceUDID: "X"), "The device is locked. Unlock the device and try again.")
    }
}

/// The lines the viewer's finger becomes for `axe touch-stream`.
final class PhysicalTouchStreamTests: XCTestCase {
    let screen = SimulatorScreenSize(width: 420, height: 912, scale: 3)

    func testAFingerIsItsPointsOnTheScreen() {
        let touch = LiveTouchEvent(phase: .down, first: TouchRatio(x: 0.5, y: 0.72))
        let points = PhysicalTouchStream.points(touch, screen: screen)
        XCTAssertEqual(PhysicalTouchStream.line(.down, points), "down 210 656.6")
        XCTAssertEqual(PhysicalTouchStream.line(.move, [TouchPoint(x: 210, y: 500.04)]), "move 210 500")
        XCTAssertEqual(PhysicalTouchStream.line(.up, [TouchPoint(x: 0, y: 912)]), "up 0 912")
    }

    func testTwoFingersAreOneLine() {
        let touch = LiveTouchEvent(phase: .move, first: TouchRatio(x: 0.25, y: 0.5), second: TouchRatio(x: 0.75, y: 0.5))
        XCTAssertEqual(PhysicalTouchStream.line(.move, PhysicalTouchStream.points(touch, screen: screen)), "move 105 456 315 456")
    }

    func testAFingerFromTheBottomOrTheLeftComesFromThatEdge() {
        XCTAssertEqual(PhysicalTouchStream.edge(for: TouchPoint(x: 210, y: 910), screen: screen), "bottom")
        XCTAssertEqual(PhysicalTouchStream.edge(for: TouchPoint(x: 3, y: 400), screen: screen), "left")
        XCTAssertNil(PhysicalTouchStream.edge(for: TouchPoint(x: 210, y: 2), screen: screen), "a swipe from the top needs none")
        XCTAssertNil(PhysicalTouchStream.edge(for: TouchPoint(x: 210, y: 456), screen: screen))
        XCTAssertEqual(PhysicalTouchStream.line(.down, [TouchPoint(x: 210, y: 910)], edge: "bottom"), "down 210 910 edge=bottom")
    }

    func testAKeyWithItsModifiers() {
        XCTAssertEqual(PhysicalTouchStream.keyLine(usage: 4, modifiers: []), "key 4")
        XCTAssertEqual(PhysicalTouchStream.keyLine(usage: 25, modifiers: [227]), "key 25 227")
    }

    func testAnotherCommandHoldingTheDeviceIsWaitedOut() async throws {
        XCTAssertTrue(AxeClient.isBusy(AxeFailure(code: "busy", message: "Another AXe command owns this physical device.")))
        XCTAssertTrue(AxeClient.isBusy(AxeFailure(code: nil, message: "Another AXe command owns this physical device.")))
        XCTAssertFalse(AxeClient.isBusy(AxeFailure(code: "deviceLocked", message: "Unlock the device")))
        let tries = Counter()
        let answer = try await AxeClient.waitingOutBusy { () async throws -> String in
            if tries.next() < 3 { throw AxeFailure(code: "busy", message: "Another AXe command owns this physical device.") }
            return "done"
        }
        XCTAssertEqual(answer, "done")
        XCTAssertEqual(tries.value, 4, "three times busy, then the answer")
        do {
            _ = try await AxeClient.waitingOutBusy { () async throws -> String in throw AxeFailure(code: "deviceLocked", message: "Unlock the device") }
            XCTFail("another failure is not waited out")
        } catch let failure as AxeFailure {
            XCTAssertEqual(failure.code, "deviceLocked")
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func next() -> Int { lock.withLock { defer { count += 1 }; return count } }
    }
}

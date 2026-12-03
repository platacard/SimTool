import XCTest
@testable import SimToolCore

final class PhysicalDeviceConsentTests: XCTestCase {
    private let phone = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Alex’s iPhone", runtime: "iOS 27.2", state: "Booted", isAvailable: true, kind: .physical)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("consent-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var questions: [PhysicalDeviceConsent.Question] = []
        func add(_ question: PhysicalDeviceConsent.Question) { lock.withLock { questions.append(question) } }
        var all: [PhysicalDeviceConsent.Question] { lock.withLock { questions } }
    }

    private func asker(_ answer: PhysicalDeviceConsent.Answer, _ asked: Asked) -> PhysicalDeviceConsent.Asker {
        { question in
            asked.add(question)
            return answer
        }
    }

    func testAServerAsksEveryTimeItStartsOnADevice() async throws {
        let asked = Asked()
        try await PhysicalDeviceConsent.requireForServer(phone, directory: "/work/app", ask: asker(.allowed, asked))
        try await PhysicalDeviceConsent.requireForServer(phone, directory: "/work/app", ask: asker(.allowed, asked))
        XCTAssertEqual(asked.all.count, 2)
        XCTAssertEqual(asked.all.first?.header, "Allow SimTool to connect to “Alex’s iPhone”?")
        XCTAssertEqual(asked.all.first?.message, "`simtool serve` wants to control this device (00008150-000A1B2C3D4E5F60).\n\nStarted in /work/app.")
    }

    func testAnythingButAllowKeepsSimToolOffTheDevice() async {
        for (answer, words) in [
            (PhysicalDeviceConsent.Answer.refused, "Don't Allow"),
            (.unanswered, "nobody answered"),
            (.unavailable, "no screen to ask on"),
        ] {
            do {
                try await PhysicalDeviceConsent.requireForServer(phone, ask: asker(answer, Asked()))
                XCTFail("\(answer) let the server on the device")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(words), error.localizedDescription)
            }
        }
    }

    func testASimulatorIsNotAskedAboutEvenDrivenAsADevice() async throws {
        let asked = Asked()
        var simulator = SimulatorDevice(udid: UUID().uuidString, name: "iPhone 17", runtime: "iOS 26.4", state: "Booted", isAvailable: true)
        try await PhysicalDeviceConsent.requireForServer(simulator, ask: asker(.refused, asked))
        simulator.kind = .physical
        try await PhysicalDeviceConsent.requireForServer(simulator, ask: asker(.refused, asked))
        try await PhysicalDeviceConsent.requireForCommand(simulator, command: "simtool input tap", store: .init(root: root), isServed: { _ in false }, ask: asker(.refused, asked))
        XCTAssertTrue(asked.all.isEmpty)
    }

    func testACommandsAllowCoversTheCommandsOfTheNextTenMinutes() async throws {
        let asked = Asked()
        let store = PhysicalDeviceConsent.Store(root: root)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func command(at offset: TimeInterval) async throws {
            try await PhysicalDeviceConsent.requireForCommand(phone, command: "simtool input tap", directory: "/work/app", store: store, isServed: { _ in false }, now: start.addingTimeInterval(offset), ask: asker(.allowed, asked))
        }
        try await command(at: 0)
        try await command(at: 30)
        try await command(at: 599)
        XCTAssertEqual(asked.all.count, 1, "a run of commands is one question")
        XCTAssertEqual(asked.all.first?.command, "simtool input tap")
        try await command(at: 601)
        XCTAssertEqual(asked.all.count, 2, "ten minutes on, it asks again")
    }

    func testARefusedCommandLeavesNothingBehind() async throws {
        let asked = Asked()
        let store = PhysicalDeviceConsent.Store(root: root)
        for _ in 0..<2 {
            do {
                try await PhysicalDeviceConsent.requireForCommand(phone, command: "simtool ax tree", store: store, isServed: { _ in false }, ask: asker(.refused, asked))
                XCTFail("a refused command went through")
            } catch {}
        }
        XCTAssertEqual(asked.all.count, 2)
        XCTAssertNil(store.allowedAt(udid: phone.udid))
    }

    func testACommandOnADeviceAServerIsOnDoesNotAsk() async throws {
        let asked = Asked()
        let udid = phone.udid
        try await PhysicalDeviceConsent.requireForCommand(phone, command: "simtool input tap", store: .init(root: root), isServed: { $0 == udid }, ask: asker(.refused, asked))
        XCTAssertTrue(asked.all.isEmpty)
    }

    func testAnAllowIsOneDevicesOwn() async throws {
        let asked = Asked()
        let store = PhysicalDeviceConsent.Store(root: root)
        let pad = SimulatorDevice(udid: "00008112-001122334455667A", name: "iPad", runtime: "iPadOS 27.2", state: "Booted", isAvailable: true, kind: .physical)
        try await PhysicalDeviceConsent.requireForCommand(phone, command: "simtool input tap", store: store, isServed: { _ in false }, ask: asker(.allowed, asked))
        try await PhysicalDeviceConsent.requireForCommand(pad, command: "simtool input tap", store: store, isServed: { _ in false }, ask: asker(.allowed, asked))
        XCTAssertEqual(asked.all.map(\.deviceName), ["Alex’s iPhone", "iPad"])
    }

    func testReadsTheAlertsButtons() {
        XCTAssertEqual(PhysicalDeviceConsent.answer(status: 0, response: 1), .allowed)
        XCTAssertEqual(PhysicalDeviceConsent.answer(status: 0, response: 0), .refused, "the default button is Don't Allow")
        XCTAssertEqual(PhysicalDeviceConsent.answer(status: 0, response: 3), .unanswered, "the alert timed out")
        XCTAssertEqual(PhysicalDeviceConsent.answer(status: -1, response: 0), .unavailable)
    }
}

import Foundation
import XCTest
@testable import SimToolCore

// `axe device-metrics` lines, the samples a server keeps of them, and the AXe it keeps running
// while the Performance tab asks — a script that answers as AXe does stands in for the device.
final class DevicePerformanceTests: XCTestCase {
    func testReadsEachLineAXeWrites() throws {
        XCTAssertEqual(DeviceMetricsLine.parse(#"{"event":"ready","sources":["sysmontap","graphics","energy"]}"#),
                       .ready(sources: ["sysmontap", "graphics", "energy"]))
        XCTAssertEqual(DeviceMetricsLine.parse(#"{"bundleId":"com.example.app","event":"app","pid":37}"#),
                       .app(bundleId: "com.example.app", pid: 37))
        XCTAssertEqual(DeviceMetricsLine.parse(#"{"bundleId":null,"event":"app","pid":null}"#), .app(bundleId: nil, pid: nil))
        XCTAssertEqual(DeviceMetricsLine.parse(#"{"code":"deviceSilent","event":"error","message":"gone"}"#),
                       .error(code: "deviceSilent", message: "gone"))
        XCTAssertNil(DeviceMetricsLine.parse("not json"))
        XCTAssertNil(DeviceMetricsLine.parse(#"{"event":"opened"}"#))

        let line = #"{"app":{"bundleId":"com.example.app","cpu":1.8,"energy":{"cpu":5.66,"display":0,"gpu":0.17,"thermalState":0,"total":5.83},"memory":182258200,"name":"Example","pid":37,"power":2.8},"cpu":{"cores":6,"load":64.1},"event":"sample","fps":59,"gpu":{"device":38,"renderer":37,"tiler":10},"processes":[{"cpu":2.9,"memory":3376464,"name":"DTServiceHub","pid":1041,"power":6.7}],"time":1796156114.301}"#
        guard case .sample(let sample)? = DeviceMetricsLine.parse(line) else { return XCTFail("a sample line") }
        XCTAssertEqual(sample.time, 1796156114.301)
        XCTAssertEqual(sample.cpu, .init(load: 64.1, cores: 6))
        XCTAssertEqual(sample.gpu?.device, 38)
        XCTAssertEqual(sample.fps, 59)
        XCTAssertEqual(sample.processes?.first?.name, "DTServiceHub")
        XCTAssertEqual(sample.app?.pid, 37)
        XCTAssertEqual(sample.app?.energy?.gpu, 0.17)
        XCTAssertNil(sample.app?.energy?.networking)

        guard case .sample(let bare)? = DeviceMetricsLine.parse(#"{"event":"sample","time":5,"gpu":{"device":1}}"#) else {
            return XCTFail("a sample with one source")
        }
        XCTAssertNil(bare.cpu)
        XCTAssertNil(bare.app)
    }

    func testKeepsTheLastSamplesNumberedAndTheMarksAmongThem() {
        var log = DevicePerformanceLog(capacity: 3)
        let sample = { (time: Double) in DevicePerformanceSample(seq: 0, time: time) }
        log.append(sample(10))
        let first = log.mark("  ", at: 10.5)
        XCTAssertEqual(first.label, "Mark 1")
        XCTAssertEqual(log.mark(String(repeating: "x", count: 200), at: 12).label.count, 80)
        for time in [11.0, 12, 13] { log.append(sample(time)) }
        XCTAssertEqual(log.samples.map(\.seq), [2, 3, 4])
        XCTAssertEqual(log.samples.map(\.time), [11, 12, 13])
        XCTAssertEqual(log.marks.map(\.id), [2], "a mark older than every sample kept goes with them")
        XCTAssertEqual(log.samples(after: nil).count, 3)
        XCTAssertEqual(log.samples(after: 3).map(\.seq), [4])
        XCTAssertEqual(log.samples(after: 1).map(\.seq), [2, 3, 4], "a client behind the ring gets what is kept")
        XCTAssertEqual(log.samples(after: 4), [])

        // A mark set on the charts at an earlier moment takes its place in time; one can be taken away.
        let earlier = log.mark("Earlier", at: 11.5)
        XCTAssertEqual(log.marks.map(\.label), ["Earlier", String(repeating: "x", count: 80)])
        XCTAssertTrue(log.removeMark(id: earlier.id))
        XCTAssertFalse(log.removeMark(id: earlier.id))
        XCTAssertEqual(log.marks.map(\.id), [2])

        log.clear()
        XCTAssertTrue(log.samples.isEmpty && log.marks.isEmpty)
        XCTAssertEqual(log.append(sample(20)).seq, 5, "numbering goes on after a clear")
    }

    func testASimulatorIsTold() throws {
        let snapshot = DevicePerformanceSnapshot.unsupported(deviceName: "iPhone 17", message: "a simulator")
        let object = try JSONSerialization.jsonObject(with: JSON.data(snapshot, pretty: false)) as? [String: Any]
        XCTAssertEqual(object?["supported"] as? Bool, false)
        XCTAssertEqual(object?["state"] as? String, "unavailable")
        XCTAssertEqual((object?["samples"] as? [Any])?.count, 0)
    }

    // MARK: - AXe, stood in for by a script

    private func fakeAxe(_ body: String) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("axe")
        let heard = directory.appendingPathComponent("heard")
        try ("#!/bin/bash\nHEARD='\(heard.path)'\necho \"$@\" > \"$HEARD\"\n" + body).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (script, heard)
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(condition(), "waited for \(what)")
    }

    func testReadsTheDeviceOnlyOnceStartedFollowsTheAppAndStopsWhenPaused() throws {
        let (axe, heard) = try fakeAxe(#"""
        echo '{"event":"ready","sources":["sysmontap","graphics"]}'
        echo '{"event":"app","bundleId":"com.example.app","pid":42}'
        for t in 1 2 3; do
          echo "{\"event\":\"sample\",\"time\":$t,\"cpu\":{\"load\":12,\"cores\":6},\"app\":{\"bundleId\":\"com.example.app\",\"pid\":42,\"cpu\":3}}"
        done
        while read -r line; do echo "$line" >> "$HEARD"; done
        """#)
        let monitor = DevicePerformanceMonitor(udid: "00008150-000A1B2C3D4E5F60", deviceName: "iPhone", transport: "localNetwork",
                                               locateAxe: { axe })
        defer { monitor.stop() }

        // Looking reads nothing: the tab shows a paused monitor until a person starts it.
        let paused = monitor.snapshot(after: nil, app: "com.example.app")
        XCTAssertTrue(paused.supported)
        XCTAssertEqual(paused.state, .idle)
        XCTAssertEqual(paused.sampling, false)
        XCTAssertEqual(paused.device, .init(name: "iPhone", transport: "localNetwork"))
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertFalse(monitor.isReading)

        monitor.setSampling(true)
        let first = monitor.snapshot(after: nil, app: "com.example.app")
        XCTAssertEqual(first.sampling, true)
        var latest = first
        waitFor("three samples") {
            latest = monitor.snapshot(after: nil, app: "com.example.app")
            return latest.samples.count == 3
        }
        XCTAssertEqual(latest.state, .running)
        XCTAssertEqual(latest.sources, ["sysmontap", "graphics"])
        XCTAssertEqual(latest.app, .init(bundleId: "com.example.app", pid: 42))
        XCTAssertEqual(latest.samples.map(\.seq), [1, 2, 3])
        XCTAssertEqual(monitor.snapshot(after: 2, app: "com.example.app").samples.map(\.time), [3])
        XCTAssertEqual(try String(contentsOf: heard, encoding: .utf8).components(separatedBy: "\n").first,
                       "device-metrics --udid 00008150-000A1B2C3D4E5F60 --interval 1.0 --bundle-id com.example.app")

        let other = monitor.snapshot(after: 3, app: "com.example.other")
        XCTAssertEqual(other.app, .init(bundleId: "com.example.other", pid: nil))
        waitFor("the new app on AXe's input") {
            (try? String(contentsOf: heard, encoding: .utf8))?.contains("app com.example.other") == true
        }

        let mark = monitor.addMark("Opened")
        XCTAssertEqual(monitor.snapshot(after: 3, app: "com.example.other").marks, [mark])

        // Nobody asks, and AXe goes on reading: sampling holds until it is paused.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(monitor.isReading)
        monitor.setSampling(false)
        XCTAssertFalse(monitor.isReading)
        XCTAssertEqual(monitor.snapshot(after: nil, app: nil).state, .idle)
    }

    func testAnAXeThatEndsIsStartedAgainAndOneWithoutTheCommandIsSaidSo() throws {
        let (failing, _) = try fakeAxe(#"""
        echo '{"code":"deviceSilent","event":"error","message":"The device sent nothing for 6 seconds"}'
        exit 1
        """#)
        let monitor = DevicePerformanceMonitor(udid: "U", deviceName: "iPhone", transport: nil, locateAxe: { failing })
        defer { monitor.stop() }
        monitor.setSampling(true)
        var snapshot = monitor.snapshot(after: nil, app: nil)
        waitFor("a retry") {
            snapshot = monitor.snapshot(after: nil, app: nil)
            return snapshot.state == .retrying
        }
        XCTAssertEqual(snapshot.message, "The device stopped answering — locked, or its connection dropped. Reading again shortly.")

        let (old, _) = try fakeAxe(#"""
        echo "Error: Unexpected argument 'device-metrics'" >&2
        exit 64
        """#)
        let withoutCommand = DevicePerformanceMonitor(udid: "U", deviceName: "iPhone", transport: nil, locateAxe: { old })
        defer { withoutCommand.stop() }
        withoutCommand.setSampling(true)
        waitFor("an AXe without the command") { withoutCommand.snapshot(after: nil, app: nil).state == .unavailable }
        XCTAssertTrue(withoutCommand.snapshot(after: nil, app: nil).message?.contains("has no device-metrics") == true)
    }
}

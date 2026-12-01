import Foundation
import XCTest
@testable import SimToolCore

// A performance recording: what its samples come to, split at its marks, kept in the project.
final class DevicePerformanceRecordingTests: XCTestCase {
    private func sample(_ time: Double, fps: Double? = nil, load: Double? = nil, appCPU: Double? = nil,
                        energy: Double? = nil, memory: Int? = nil) -> DevicePerformanceSample {
        DevicePerformanceSample(seq: 0, time: time, cpu: load.map { .init(load: $0, cores: 6) }, gpu: .init(device: 40),
            fps: fps, app: .init(bundleId: "com.example.app", pid: 7, cpu: appCPU, memory: memory,
                                 energy: energy.map { .init(total: $0) }))
    }

    func testStatsAreNearestRankAndNoValuesAreNone() {
        let stats = DevicePerformanceStats.of([60, 58, 30, 60, 59, 60, 60, 12, 60, 60])
        XCTAssertEqual(stats?.count, 10)
        XCTAssertEqual(stats?.avg, 51.9)
        XCTAssertEqual(stats?.min, 12)
        XCTAssertEqual(stats?.p5, 12)
        XCTAssertEqual(stats?.p50, 60)
        XCTAssertEqual(stats?.p95, 60)
        XCTAssertEqual(stats?.max, 60)
        XCTAssertNil(DevicePerformanceStats.of([]))
        XCTAssertEqual(DevicePerformanceStats.of([.nan, 3])?.count, 1)
    }

    func testASummaryPutsCPUAsAShareOfAllCores() {
        let summary = DevicePerformanceSummary.of([
            sample(10, fps: 60, load: 120, appCPU: 60, energy: 20, memory: 104_857_600),
            sample(11, fps: 30, load: 240, appCPU: 120, energy: 40, memory: 209_715_200),
        ])
        XCTAssertEqual(summary.seconds, 1)
        XCTAssertEqual(summary.samples, 2)
        XCTAssertEqual(summary.fps?.avg, 45)
        XCTAssertEqual(summary.cpu?.avg, 30, "120 and 240 of six cores' 600")
        XCTAssertEqual(summary.appCPU?.max, 20)
        XCTAssertEqual(summary.appEnergy?.avg, 30)
        XCTAssertEqual(summary.appMemoryMB?.max, 200)
        XCTAssertEqual(summary.gpu?.avg, 40)
    }

    func testARecordingKeepsItsStretchAndSplitsItAtItsMarks() {
        let samples = (0..<10).map { sample(100 + Double($0), fps: $0 < 5 ? 60 : 30) } + [sample(99), sample(200)]
        let marks = [DevicePerformanceMark(id: 1, time: 104.6, label: "Effect open"),
                     DevicePerformanceMark(id: 2, time: 104.8, label: "Twice"),
                     DevicePerformanceMark(id: 3, time: 150, label: "Outside")]
        let recording = DevicePerformanceRecording.make(id: "r1", name: "Effect", start: 100, end: 110,
            device: .init(name: "iPhone"), app: "com.example.app", picturePaused: true, intervalSeconds: 1,
            samples: samples, marks: marks)
        XCTAssertEqual(recording.samples?.count, 10, "samples outside the recording are not its")
        XCTAssertEqual(recording.marks.map(\.label), ["Effect open", "Twice"])
        XCTAssertEqual(recording.segments.map(\.label), ["Start", "Twice"], "a stretch with no sample is left out")
        XCTAssertEqual(recording.segments.first?.summary.fps?.avg, 60)
        XCTAssertEqual(recording.segments.last?.summary.fps?.avg, 30)
        XCTAssertEqual(recording.summary.samples, 10)
        XCTAssertNil(recording.listing.samples)
    }

    func testTheStoreKeepsRecordingsNewestFirstAndRefusesWhatIsNotAnID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-perf-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DevicePerformanceRecordingStore(root: root)
        XCTAssertEqual(store.list(), [])
        func recording(_ id: String, _ start: Double) -> DevicePerformanceRecording {
            .make(id: id, name: id, start: start, end: start + 2, device: .init(name: "iPhone"), app: nil,
                  picturePaused: false, intervalSeconds: 1, samples: [sample(start + 1, fps: 60)], marks: [])
        }
        try store.save(recording("20261201-100000-aaaa", 100))
        try store.save(recording("20261201-110000-bbbb", 200))
        try Data("not json".utf8).write(to: root.appendingPathComponent("broken.json"))
        XCTAssertEqual(store.list().map(\.id), ["20261201-110000-bbbb", "20261201-100000-aaaa"])
        XCTAssertNil(store.list().first?.samples)
        XCTAssertEqual(try store.load("20261201-100000-aaaa").samples?.count, 1)
        try store.delete("20261201-100000-aaaa")
        XCTAssertEqual(store.list().map(\.id), ["20261201-110000-bbbb"])
        XCTAssertThrowsError(try store.load("../secrets"))
        XCTAssertThrowsError(try store.delete("nothing-here"))
        XCTAssertTrue(DevicePerformanceRecordingStore.isValidID(DevicePerformanceRecordingStore.makeID()))
    }

    func testARecordingKeepsAXeReadingWithNobodyWatchingAndKeepsItsMarks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-perf-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let axe = directory.appendingPathComponent("axe")
        try #"""
        #!/bin/bash
        echo '{"event":"ready","sources":["sysmontap"]}'
        ( while true; do echo "{\"event\":\"sample\",\"time\":$(date +%s),\"fps\":60,\"cpu\":{\"load\":60,\"cores\":6}}"; sleep 0.2; done ) &
        while read -r line; do :; done
        kill %1
        """#.write(to: axe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: axe.path)
        let monitor = DevicePerformanceMonitor(udid: "U", deviceName: "iPhone", transport: "localNetwork",
                                               locateAxe: { axe })
        defer { monitor.stop() }

        let started = try monitor.startRecording(name: "  ", context: .init(device: .init(name: "iPhone"), app: nil, picturePaused: true))
        XCTAssertEqual(started.name, "Recording")
        XCTAssertThrowsError(try monitor.startRecording(name: "Again", context: .init(device: .init(name: "iPhone"), app: nil, picturePaused: false)))
        XCTAssertEqual(monitor.snapshot(after: nil, app: nil).recording, started)
        // Sampling never started: the recording alone keeps AXe reading.
        Thread.sleep(forTimeInterval: 1.6)
        XCTAssertTrue(monitor.isReading)
        _ = monitor.addMark("Effect open")
        // Set on the charts before the recording began: the live charts keep it, the recording does not.
        _ = monitor.addMark("Before", at: started.startedAt - 30)
        let wrong = monitor.addMark("Wrong")
        XCTAssertTrue(monitor.removeMark(id: wrong.id))
        Thread.sleep(forTimeInterval: 0.6)

        let recording = try XCTUnwrap(monitor.stopRecording(at: Date().addingTimeInterval(2)))
        XCTAssertEqual(recording.id, started.id)
        XCTAssertTrue(recording.picturePaused)
        XCTAssertEqual(recording.marks.map(\.label), ["Effect open"])
        XCTAssertGreaterThan(recording.samples?.count ?? 0, 3)
        XCTAssertEqual(recording.summary.fps?.avg, 60)
        XCTAssertEqual(recording.summary.cpu?.avg, 10)
        XCTAssertNil(monitor.activeRecording)
        XCTAssertNil(monitor.stopRecording())
        // The live charts show where it started and stopped; the recording itself has only its own marks.
        XCTAssertEqual(monitor.snapshot(after: nil, app: nil).marks.map(\.label),
                       ["Before", "Recording “Recording” started", "Effect open", "Recording “Recording” stopped"])
        XCTAssertEqual(monitor.snapshot(after: nil, app: nil).marks[1].time, started.startedAt)

        // Read all the time: AXe goes on with nobody watching, and stops once that is off.
        // The recording over and sampling paused: nothing reads the device.
        XCTAssertFalse(monitor.isReading)
        XCTAssertEqual(monitor.snapshot(after: nil, app: nil).sampling, false)
    }
}

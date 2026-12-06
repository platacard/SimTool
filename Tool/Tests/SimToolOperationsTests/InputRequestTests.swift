import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// The checks every input command made before it touched a device, the
/// queue that keeps gestures apart, and the helper's lifetime.
final class InputRequestTests: XCTestCase {
    private func message(_ build: () throws -> InputRequest) -> String {
        do {
            _ = try build()
            return ""
        } catch {
            return (error as? SimToolError)?.message ?? "\(error)"
        }
    }

    func testASwipeTakesADurationOrAVelocityNotBoth() throws {
        let both = message { try InputRequest(device: nil, action: .swipe(startX: 0, startY: 0, endX: 1, endY: 1, duration: 1, velocity: 600, hold: nil)) }
        XCTAssertTrue(both.contains("not both"), both)
        XCTAssertNoThrow(try InputRequest(device: nil, action: .swipe(startX: 0, startY: 0, endX: 1, endY: 1, duration: 1, velocity: nil, hold: nil)))
        XCTAssertNoThrow(try InputRequest(device: nil, action: .swipe(startX: 0, startY: 0, endX: 1, endY: 1, duration: nil, velocity: 600, hold: 0)))
    }

    func testAPasteTakesTextOrAnImage() throws {
        XCTAssertTrue(message { try InputRequest(device: nil, action: .paste(text: "a", image: "b.png")) }.contains("not both"))
        XCTAssertTrue(message { try InputRequest(device: nil, action: .paste(text: nil, image: nil)) }.contains("`text`"))
        XCTAssertNoThrow(try InputRequest(device: nil, action: .paste(text: "", image: nil)), "an empty text is still text")
        XCTAssertNoThrow(try InputRequest(device: nil, action: .paste(text: nil, image: "b.png")))
    }

    func testAPoseIsOneSimToolKnows() throws {
        XCTAssertNoThrow(try InputRequest(device: nil, action: .pose("book")))
        XCTAssertNoThrow(try InputRequest(device: nil, action: .pose("90")))
        XCTAssertNoThrow(try InputRequest(device: nil, action: .pose(nil)), "no pose reads the fold")
        XCTAssertThrowsError(try InputRequest(device: nil, action: .pose("sideways")))
        XCTAssertThrowsError(try InputRequest(device: nil, action: .pose("200")))
    }

    func testAFlingSpeedIsAWordOrAPositiveNumber() throws {
        XCTAssertEqual(try InputRequest.flingVelocity("slow"), FlingSpeed.slow)
        XCTAssertEqual(try InputRequest.flingVelocity(InputRequest.defaultFlingSpeed), FlingSpeed.normal)
        XCTAssertEqual(try InputRequest.flingVelocity("fast"), FlingSpeed.fast)
        XCTAssertEqual(try InputRequest.flingVelocity("1500"), 1500)
        XCTAssertThrowsError(try InputRequest.flingVelocity("zippy"))
        XCTAssertThrowsError(try InputRequest.flingVelocity("-3"))
        XCTAssertThrowsError(try InputRequest.flingVelocity("0"))
    }

    func testOnlyAGestureThatReachesAPhysicalDeviceAllowsOne() {
        XCTAssertTrue(InputOperations.allowsPhysical(.tap(x: 1, y: 2, id: nil, label: nil)))
        XCTAssertTrue(InputOperations.allowsPhysical(.button(name: "home")))
        XCTAssertTrue(InputOperations.allowsPhysical(.rotate(nil)))
        XCTAssertFalse(InputOperations.allowsPhysical(.paste(text: "a", image: nil)))
        XCTAssertFalse(InputOperations.allowsPhysical(.keyboard(.show)))
        XCTAssertFalse(InputOperations.allowsPhysical(.pose(nil)))
    }

    func testTheOrientationReadingKeepsItsKey() throws {
        let data = try JSON.compactEncoder.encode(OrientationPayload(orientation: "portrait"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"orientation":"portrait"}"#)
    }

    // MARK: - The queue

    /// What a gesture saw of the others on its device.
    private actor Overlap {
        var running = 0
        var most = 0
        var order: [Int] = []

        func enter(_ index: Int) {
            running += 1
            most = max(most, running)
            order.append(index)
        }

        func leave() { running -= 1 }
    }

    func testGesturesOnOneDeviceRunOneAfterAnother() async throws {
        let queue = DeviceInputQueue()
        let overlap = Overlap()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                // Joined in order: each call is already waiting behind the one before.
                try await Task.sleep(for: .milliseconds(10))
                group.addTask {
                    try await queue.run(udid: "A") {
                        await overlap.enter(index)
                        try await Task.sleep(for: .milliseconds(20))
                        await overlap.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let most = await overlap.most
        let order = await overlap.order
        XCTAssertEqual(most, 1)
        XCTAssertEqual(order, [0, 1, 2, 3, 4], "first come, first served")
    }

    func testDevicesDoNotWaitForEachOther() async throws {
        let queue = DeviceInputQueue()
        let overlap = Overlap()
        async let first: Void = queue.run(udid: "A") {
            await overlap.enter(0)
            try await Task.sleep(for: .milliseconds(150))
            await overlap.leave()
        }
        try await Task.sleep(for: .milliseconds(30))
        try await queue.run(udid: "B") { await overlap.enter(1) }
        let during = await overlap.running
        XCTAssertEqual(during, 2, "B ran while A was still moving")
        try await first
    }

    func testACancelledCallStopsWaitingForItsTurn() async throws {
        let queue = DeviceInputQueue()
        let holder = Task { try await queue.run(udid: "A") { try await Task.sleep(for: .milliseconds(200)) } }
        try await Task.sleep(for: .milliseconds(30))
        let waiter = Task { try await queue.run(udid: "A") { XCTFail("a cancelled call must not run") } }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("it was cancelled")
        } catch is CancellationError {}
        try await holder.value
        // The queue is free again.
        try await queue.run(udid: "A") {}
    }

    func testAFailedCallLeavesTheQueueFree() async throws {
        let queue = DeviceInputQueue()
        do {
            try await queue.run(udid: "A") { throw SimToolError("boom") }
            XCTFail("it threw")
        } catch {}
        try await queue.run(udid: "A") {}
    }

    // MARK: - The helper's lease

    private actor Closings {
        var count = 0
        func closed() { count += 1 }
    }

    func testTheHelperClosesOnceIdle() async throws {
        let closings = Closings()
        let lease = InputHelperLease(idleTimeout: 0.15) { await closings.closed() }
        try await lease.use {}
        var count = await closings.count
        XCTAssertEqual(count, 0, "it stays for the next gesture")
        try await Task.sleep(for: .milliseconds(450))
        count = await closings.count
        XCTAssertEqual(count, 1)
    }

    func testAnotherGestureKeepsTheHelperOpen() async throws {
        let closings = Closings()
        let lease = InputHelperLease(idleTimeout: 0.3) { await closings.closed() }
        for _ in 0..<4 {
            try await lease.use {}
            try await Task.sleep(for: .milliseconds(100))
        }
        var count = await closings.count
        XCTAssertEqual(count, 0, "each use restarts the countdown")
        try await Task.sleep(for: .milliseconds(600))
        count = await closings.count
        XCTAssertEqual(count, 1)
    }

    func testTheHelperIsNotClosedUnderAGestureThatOutlastsTheTimeout() async throws {
        let closings = Closings()
        let lease = InputHelperLease(idleTimeout: 0.1) { await closings.closed() }
        try await lease.use { try await Task.sleep(for: .milliseconds(400)) }
        var count = await closings.count
        XCTAssertEqual(count, 0, "the countdown starts when the gesture is done")
        try await Task.sleep(for: .milliseconds(400))
        count = await closings.count
        XCTAssertEqual(count, 1)
    }

    func testARotationClosesTheHelperAtOnceAndOnlyOnce() async throws {
        let closings = Closings()
        let lease = InputHelperLease(idleTimeout: 0.2) { await closings.closed() }
        try await lease.use { await lease.closeNow() }
        var count = await closings.count
        XCTAssertEqual(count, 1)
        try await Task.sleep(for: .milliseconds(500))
        count = await closings.count
        XCTAssertEqual(count, 1, "nothing is left to close when the countdown would end")
    }
}

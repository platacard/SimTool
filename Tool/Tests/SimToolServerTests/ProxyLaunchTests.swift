import Foundation
import XCTest
@testable import SimToolServer

/// Which launch the proxy's status says never came through it.
final class ProxyLaunchTests: XCTestCase {
    private let now = Date()

    private func launch(secondsAgo: TimeInterval, connections: Int = 0, standing: Bool = false, pid: Int? = nil, app: String = "app.example") -> ProxyHost.Launch {
        ProxyHost.Launch(bundleId: app, pid: pid, launchedAt: now.addingTimeInterval(-secondsAgo), connections: connections, standing: standing)
    }

    func testALaunchQuietPastTheGraceIsSaid() {
        XCTAssertEqual(ProxyHost.Launch.quiet([launch(secondsAgo: 30, pid: 7)], now: now)?.pid, 7)
    }

    func testALaunchThatConnectedOrIsStillInItsGraceIsNot() {
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 30, connections: 3), launch(secondsAgo: 5)], now: now))
    }

    // A launch that failed before the app ran never connects: the app's next
    // launch is what says whether it goes through the proxy.
    func testALaterLaunchOfTheAppEndsAQuietOne() {
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 120), launch(secondsAgo: 60, connections: 4)], now: now))
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 120), launch(secondsAgo: 5)], now: now), "the next launch is still in its grace")
        XCTAssertEqual(ProxyHost.Launch.quiet([launch(secondsAgo: 120, pid: 1), launch(secondsAgo: 60, pid: 2)], now: now)?.pid, 2)
    }

    func testAnotherAppsLaunchDoesNotEndAQuietOne() {
        let quiet = ProxyHost.Launch.quiet([launch(secondsAgo: 120, pid: 1), launch(secondsAgo: 60, connections: 4, app: "other.example")], now: now)
        XCTAssertEqual(quiet?.pid, 1)
    }

    // Only the server's simulator trusts the interception authority.
    func testALaunchOnAnotherDeviceIsNotTheServers() {
        XCTAssertTrue(StreamServer.isOwnDevice("ABC-1", serverDevice: "abc-1"))
        XCTAssertTrue(StreamServer.isOwnDevice(nil, serverDevice: "ABC-1"), "a client that does not say is taken to launch on the server's")
        XCTAssertFalse(StreamServer.isOwnDevice("DEF-2", serverDevice: "ABC-1"))
    }

    // `serve --app` hands a label to every launch from its process before
    // there is one: nobody launched with it, so nobody is quiet.
    func testAStandingLabelNobodyUsedIsNoLaunch() {
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 600, standing: true)], now: now))
    }
}

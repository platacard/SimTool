import Foundation
import XCTest
@testable import SimToolServer

/// Which launch the proxy's status says never came through it.
final class ProxyLaunchTests: XCTestCase {
    private let now = Date()

    private func launch(secondsAgo: TimeInterval, connections: Int = 0, standing: Bool = false, pid: Int? = nil) -> ProxyHost.Launch {
        ProxyHost.Launch(bundleId: "app.example", pid: pid, launchedAt: now.addingTimeInterval(-secondsAgo), connections: connections, standing: standing)
    }

    func testALaunchQuietPastTheGraceIsSaid() {
        XCTAssertEqual(ProxyHost.Launch.quiet([launch(secondsAgo: 30, pid: 7)], now: now)?.pid, 7)
    }

    func testALaunchThatConnectedOrIsStillInItsGraceIsNot() {
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 30, connections: 3), launch(secondsAgo: 5)], now: now))
    }

    // `serve --app` hands a label to every launch from its process before
    // there is one: nobody launched with it, so nobody is quiet.
    func testAStandingLabelNobodyUsedIsNoLaunch() {
        XCTAssertNil(ProxyHost.Launch.quiet([launch(secondsAgo: 600, standing: true)], now: now))
    }
}

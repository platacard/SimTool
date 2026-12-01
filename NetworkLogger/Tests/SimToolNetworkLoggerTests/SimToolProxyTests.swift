import Network
import XCTest
@testable import SimToolNetworkLogger

/// The SDK's side of SimTool's proxy: reading `SIMTOOL_PROXY_URL`, and the
/// Network.framework proxy it makes. Applying it to the process is left out:
/// it would route every other test's connections too.
final class SimToolProxyTests: XCTestCase {
    func testReadsTheProxySimToolGives() throws {
        let address = try XCTUnwrap(SimToolProxy.Address("https://simtool:T0k-en_42@mac.test:3200"))
        XCTAssertEqual(address, SimToolProxy.Address("https://simtool:T0k-en_42@mac.test:3200"))
        XCTAssertEqual(address.host, "mac.test")
        XCTAssertEqual(address.port, 3200)
        XCTAssertTrue(address.secure)
        XCTAssertEqual(address.user, "simtool")
        XCTAssertEqual(address.password, "T0k-en_42")
        XCTAssertEqual(SimToolProxy.Address("http://192.168.1.6:8080")?.secure, false)
        XCTAssertEqual(SimToolProxy.Address("https://u:p%40ss@h.test:1")?.password, "p@ss")
    }

    func testAnythingElseIsNoProxy() {
        XCTAssertNil(SimToolProxy.Address("https://mac.test"), "no port")
        XCTAssertNil(SimToolProxy.Address("ftp://mac.test:21"))
        XCTAssertNil(SimToolProxy.Address("not a url"))
        XCTAssertNil(SimToolProxy.Address(""))
    }

    func testSimToolsOwnHostAndTheAppsExclusionsGoDirect() throws {
        let address = try XCTUnwrap(SimToolProxy.Address("https://simtool:t@mac.test:3200"))
        let proxy = SimToolProxy.configuration(address, excluding: ["cdn.example.com", "mac.test"])
        XCTAssertEqual(excludedDomains(proxy), ["mac.test", "cdn.example.com"])
        XCTAssertTrue(matchDomains(proxy).isEmpty, "every other host goes through the proxy")
    }

    func testOnlyTheNamedHostsWhenTheAppSaysSo() throws {
        let address = try XCTUnwrap(SimToolProxy.Address("https://simtool:t@mac.test:3200"))
        let proxy = SimToolProxy.configuration(address, only: ["api.internal.example"])
        XCTAssertEqual(matchDomains(proxy), ["api.internal.example"])
        XCTAssertEqual(excludedDomains(proxy), ["mac.test"])
    }

    func testWithoutTheVariableNothingChanges() {
        var said: [String] = []
        XCTAssertFalse(SimToolProxy.routeConnections(environment: [:], log: { said.append($0) }))
        XCTAssertTrue(said.isEmpty)
        XCTAssertFalse(SimToolProxy.routeConnections(environment: [SimToolProxy.environmentKey: "nonsense"], log: { said.append($0) }))
        XCTAssertEqual(said, ["SIMTOOL_PROXY_URL names no proxy: connections go direct"])
    }

    private func excludedDomains(_ proxy: nw_proxy_config_t) -> [String] {
        var domains: [String] = []
        nw_proxy_config_enumerate_excluded_domains(proxy) { domains.append(String(cString: $0)) }
        return domains
    }

    private func matchDomains(_ proxy: nw_proxy_config_t) -> [String] {
        var domains: [String] = []
        nw_proxy_config_enumerate_match_domains(proxy) { domains.append(String(cString: $0)) }
        return domains
    }
}

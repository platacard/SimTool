import XCTest
@testable import SimToolProxy

final class SensitiveOptionsTests: XCTestCase {
    private var pool: DescriptorPool!
    private let login = "simtool.test.v1.Login"
    private let profile = "simtool.test.v1.Profile"

    override func setUpWithError() throws {
        pool = try TestSupport.fixturePool()
    }

    private func decode(_ base64: String, type: String, _ sensitive: SensitiveOptions?) throws -> String {
        let value = try ProtoJSON.decode(try TestSupport.data(base64), messageType: type, pool: pool,
                                         options: .init(redaction: sensitive))
        return value.rendered(pretty: false)
    }

    func testMarkedFieldsAreRedacted() throws {
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.field_mark"], pool: pool)
        XCTAssertEqual(options.warnings, [])
        // A scalar, a repeated scalar (each element); the field marked through a nested extension stays visible.
        XCTAssertEqual(try decode(Fixtures.sensitiveLoginBase64, type: login, options),
                       #"{"user":"alice","password":"<redacted>","tokens":["<redacted>","<redacted>"],"pin":"1234"}"#)
        let both = SensitiveOptions(extensionNames: ["simtool.test.v1.field_mark", ".simtool.test.v1.Holder.nested_mark"], pool: pool)
        XCTAssertEqual(try decode(Fixtures.sensitiveLoginBase64, type: login, both),
                       #"{"user":"alice","password":"<redacted>","tokens":["<redacted>","<redacted>"],"pin":"<redacted>"}"#)
    }

    func testMarkedMessageFieldIsReplacedWhole() throws {
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.field_mark"], pool: pool)
        XCTAssertEqual(try decode(Fixtures.sensitiveProfileBase64, type: profile, options),
                       #"{"name":"Alice","card":{"number":"4111"},"cards":[{"number":"1"},{"number":"2"}],"byName":{"x":{"number":"3"}},"login":"<redacted>"}"#)
    }

    func testMarkedMessageTypeIsRedactedAtEveryDepth() throws {
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.message_mark"], pool: pool)
        XCTAssertEqual(try decode(Fixtures.sensitiveProfileBase64, type: profile, options),
                       #"{"name":"Alice","card":"<redacted>","cards":["<redacted>","<redacted>"],"byName":{"x":"<redacted>"},"login":{"user":"bob","password":"p"}}"#)
        // Also when the marked message is the payload itself.
        XCTAssertEqual(try decode("Cg1uIQ==", type: "simtool.test.v1.Card", options), #""<redacted>""#)
    }

    func testMessageMarkInsideAny() throws {
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.message_mark"], pool: pool)
        let any = TestSupport.bytes { w in
            w.writeField(1, bytes: Array("type.example.com/simtool.test.v1.Card".utf8))
            w.writeField(2, bytes: TestSupport.bytes { $0.writeField(1, bytes: Array("4111".utf8)) })
        }
        let bytes = TestSupport.bytes { $0.writeField(37, bytes: any) }
        let value = try ProtoJSON.decode(bytes, messageType: "simtool.test.v1.Everything", pool: pool, options: .init(redaction: options))
        XCTAssertEqual(value.rendered(pretty: false), #"{"packed":{"@type":"type.example.com/simtool.test.v1.Card","value":"<redacted>"}}"#)
    }

    func testMarkedMethods() throws {
        let methodOnly = SensitiveOptions(extensionNames: ["simtool.test.v1.method_mark"], pool: pool)
        let signIn = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/SignIn"))
        let watch = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/Watch"))
        XCTAssertTrue(methodOnly.isSensitive(method: signIn))
        XCTAssertFalse(methodOnly.isSensitive(method: watch))
        // The same number 90001 on another extendee does not mark methods.
        let fieldOnly = SensitiveOptions(extensionNames: ["simtool.test.v1.field_mark"], pool: pool)
        XCTAssertFalse(fieldOnly.isSensitive(method: signIn))
        XCTAssertFalse(SensitiveOptions(extensionNames: [], pool: pool).isSensitive(method: signIn))
    }

    func testMessageWithAnEmptyMarkValueIsStillMarked() throws {
        let card = try XCTUnwrap(pool.message("simtool.test.v1.Card"))
        XCTAssertFalse(card.options.isEmpty)
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.message_mark"], pool: pool)
        XCTAssertTrue(options.isSensitive(message: card))
        XCTAssertFalse(options.isSensitive(message: try XCTUnwrap(pool.message("simtool.test.v1.Item"))))
    }

    func testUnknownAndMisplacedNamesGoToWarnings() {
        let options = SensitiveOptions(extensionNames: ["simtool.test.v1.nope", "simtool.test.v1.enum_mark", "simtool.test.v1.field_mark"], pool: pool)
        XCTAssertEqual(options.warnings.count, 2)
        XCTAssertTrue(options.warnings[0].contains("simtool.test.v1.nope"))
        XCTAssertTrue(options.warnings[1].contains("simtool.test.v1.enum_mark"))
        XCTAssertTrue(options.warnings[1].contains("google.protobuf.EnumOptions"))
        // The valid name still works.
        XCTAssertTrue(options.isSensitive(field: pool.message(login)!.field(number: 2)!))
    }

    // MARK: Redaction by key

    func testKeyRedactionOnDecode() throws {
        let options = ProtoJSON.DecodeOptions(keyRedaction: { $0 == "password" || $0 == "number" })
        let loginValue = try ProtoJSON.decode(try TestSupport.data(Fixtures.sensitiveLoginBase64), messageType: login, pool: pool, options: options)
        XCTAssertEqual(loginValue.rendered(pretty: false), #"{"user":"alice","password":"<redacted>","tokens":["t1","t2"],"pin":"1234"}"#)
        let profileValue = try ProtoJSON.decode(try TestSupport.data(Fixtures.sensitiveProfileBase64), messageType: profile, pool: pool, options: options)
        XCTAssertEqual(profileValue.rendered(pretty: false),
                       #"{"name":"Alice","card":{"number":"<redacted>"},"cards":[{"number":"<redacted>"},{"number":"<redacted>"}],"byName":{"x":{"number":"<redacted>"}},"login":{"user":"bob","password":"<redacted>"}}"#)
    }

    func testBothRedactionsTogether() throws {
        let sensitive = SensitiveOptions(extensionNames: ["simtool.test.v1.message_mark"], pool: pool)
        let options = ProtoJSON.DecodeOptions(redaction: sensitive, keyRedaction: { $0 == "name" })
        let value = try ProtoJSON.decode(try TestSupport.data(Fixtures.sensitiveProfileBase64), messageType: profile, pool: pool, options: options)
        XCTAssertEqual(value["name"], .string("<redacted>"))
        XCTAssertEqual(value["card"], .string("<redacted>"))
        XCTAssertEqual(value["login"]?["user"], .string("bob"))
    }
}

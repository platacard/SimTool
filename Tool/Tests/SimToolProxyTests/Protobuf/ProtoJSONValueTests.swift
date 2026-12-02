import XCTest
@testable import SimToolProxy

final class ProtoJSONValueTests: XCTestCase {
    func testParsesAllValueKindsKeepingOrderAndNumberText() throws {
        let value = try ProtoJSONValue.parse(#" {"b": [1, 2.50, -0, 1E+2, 12345678901234567890], "a": {"x": null, "y": true, "z": false}, "s": "é\n"} "#)
        XCTAssertEqual(value.rendered(pretty: false),
                       #"{"b":[1,2.50,-0,1E+2,12345678901234567890],"a":{"x":null,"y":true,"z":false},"s":"é\n"}"#)
        guard case .object(let members) = value else { return XCTFail("not an object") }
        XCTAssertEqual(members.map(\.key), ["b", "a", "s"])
        XCTAssertEqual(value["s"], .string("é\n"))
    }

    func testStringEscapes() throws {
        XCTAssertEqual(try ProtoJSONValue.parse(#""\u00e9\u4e2d\ud83d\ude00\/\b\f\t\r\n\"\\""#),
                       .string("é中😀/\u{08}\u{0C}\t\r\n\"\\"))
    }

    func testRejectsMalformedJSON() {
        let bad = [
            "", " ", "{", "[1,", "[1,]", "{\"a\":1,}", "{\"a\"}", "{a:1}", "'a'", "01", "-", "1.", ".5", "1e", "+1", "NaN", "Infinity",
            "tru", "nul", "[1 2]", "{\"a\":1 \"b\":2}", "\"abc", "\"a\nb\"", "\"\\x\"", "\"\\u12\"", "\"\\ud800\"", "\"\\udc00\"",
            "\"\\ud800\\u0041\"", "1 2", "{} x", "[]]", "\u{FEFF}{}",
        ]
        for text in bad {
            XCTAssertThrowsError(try ProtoJSONValue.parse(text), "should reject \(text.debugDescription)")
        }
    }

    func testRejectsExcessiveDepth() {
        XCTAssertThrowsError(try ProtoJSONValue.parse(String(repeating: "[", count: 500) + String(repeating: "]", count: 500)))
        XCTAssertNoThrow(try ProtoJSONValue.parse(String(repeating: "[", count: 50) + String(repeating: "]", count: 50)))
    }

    func testPrettyPrinting() throws {
        let value = try ProtoJSONValue.parse(#"{"a":[1,{"b":"c"},[]],"d":{},"e":"é\u0001"}"#)
        XCTAssertEqual(value.rendered(pretty: true), """
        {
          "a": [
            1,
            {
              "b": "c"
            },
            []
          ],
          "d": {},
          "e": "é\\u0001"
        }
        """)
        XCTAssertEqual(ProtoJSONValue.array([]).rendered(pretty: true), "[]")
        XCTAssertEqual(ProtoJSONValue.string("a").rendered(pretty: true), "\"a\"")
    }

    func testControlCharactersAreEscaped() {
        XCTAssertEqual(ProtoJSONValue.string("\u{00}\u{1F}\u{7F}\t").rendered(pretty: false), "\"\\u0000\\u001f\u{7F}\\t\"")
        // Printed output parses back to the same value.
        let value = ProtoJSONValue.object([("k\"ey", .string("v\u{01}\\"))])
        XCTAssertEqual(try ProtoJSONValue.parse(value.rendered(pretty: true)), value)
    }

    func testEqualityIsOrderSensitiveAndExact() {
        XCTAssertEqual(ProtoJSONValue.number("1"), .number("1"))
        XCTAssertNotEqual(ProtoJSONValue.number("1"), .number("1.0"))
        XCTAssertNotEqual(ProtoJSONValue.object([("a", .null), ("b", .null)]), .object([("b", .null), ("a", .null)]))
    }

    func testRedactingKeysAtAnyDepth() throws {
        let value = try ProtoJSONValue.parse(#"{"password":"p","user":"u","nested":{"token":{"x":1},"list":[{"password":2},{"ok":3}]}}"#)
        let redacted = value.redactingKeys(where: { $0 == "password" || $0 == "token" })
        XCTAssertEqual(redacted.rendered(pretty: false),
                       #"{"password":"<redacted>","user":"u","nested":{"token":"<redacted>","list":[{"password":"<redacted>"},{"ok":3}]}}"#)
        XCTAssertEqual(value.redactingKeys(where: { $0 == "user" }, replacement: "***")["user"], .string("***"))
    }
}

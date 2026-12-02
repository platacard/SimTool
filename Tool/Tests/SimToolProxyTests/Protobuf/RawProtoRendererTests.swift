import XCTest
@testable import SimToolProxy

final class RawProtoRendererTests: XCTestCase {
    private func render(_ bytes: [UInt8]) -> String? {
        RawProtoRenderer.render(Data(bytes))?.rendered(pretty: false)
    }

    func testNestedMessageAndString() {
        // 1: "abc", 2: { 1: 5 }
        XCTAssertEqual(render([0x0A, 3, 0x61, 0x62, 0x63, 0x12, 2, 0x08, 0x05]), #"{"1":"abc","2":{"1":5}}"#)
    }

    func testRepeatedNumbersBecomeArraysInWireOrder() {
        XCTAssertEqual(render([0x08, 1, 0x10, 9, 0x08, 2, 0x08, 3]), #"{"1":[1,2,3],"2":9}"#)
        XCTAssertEqual(render([0x0A, 1, 0x78, 0x0A, 2, 0x08, 0x01]), #"{"1":["x",{"1":1}]}"#)
    }

    func testNumberKinds() {
        // varint above 2^53 is a string, fixed32 a number, fixed64 a string.
        var w = ProtoWriter()
        w.writeField(1, varint: (1 << 53) + 1)
        w.writeField(2, varint: 1 << 53)
        w.writeTag(3, .fixed32)
        w.writeFixed32(0xFFFF_FFFF)
        w.writeTag(4, .fixed64)
        w.writeFixed64(5)
        XCTAssertEqual(render(w.bytes), #"{"1":"9007199254740993","2":9007199254740992,"3":4294967295,"4":"5"}"#)
    }

    func testBinaryAndEmptyLengthDelimited() {
        XCTAssertEqual(render([0x0A, 2, 0xFF, 0xFE]), #"{"1":"base64://4="}"#)
        XCTAssertEqual(render([0x0A, 0]), #"{"1":""}"#)
        // Control characters keep a string from being shown as text.
        XCTAssertEqual(render([0x0A, 2, 0x01, 0x02]), #"{"1":"base64:AQI="}"#)
    }

    func testTextWithWhitespaceControlsIsAString() {
        let text = Array("hi\nthere\t!".utf8)
        XCTAssertEqual(render([0x0A, UInt8(text.count)] + text), #"{"1":"hi\nthere\t!"}"#)
        let unicode = Array("héllo wörld, привет".utf8)
        XCTAssertEqual(render([0x0A, UInt8(unicode.count)] + unicode), #"{"1":"héllo wörld, привет"}"#)
    }

    func testBytesThatAreNotAMessageGiveNil() {
        XCTAssertNil(render([0x08]))                 // truncated varint
        XCTAssertNil(render([0x07]))                 // wire type 7
        XCTAssertNil(render([0x0B]))                 // start group
        XCTAssertNil(render([0x00, 0x01]))           // field number 0
        XCTAssertNil(render([0x0A, 5, 1]))           // length past the end
        XCTAssertNil(render(Array("hello".utf8)))
        XCTAssertEqual(render([]), "{}")
    }

    func testDepthLimit() {
        var bytes: [UInt8] = [0x08, 0x01]
        for _ in 0..<40 {
            var w = ProtoWriter()
            w.writeField(1, bytes: bytes)
            bytes = w.bytes
        }
        guard let rendered = RawProtoRenderer.render(Data(bytes)) else { return XCTFail("did not render") }
        var depth = 0
        var current = rendered
        while let inner = current["1"], case .object = inner {
            depth += 1
            current = inner
        }
        XCTAssertEqual(depth, 32)
        guard case .string(let cut)? = current["1"] else { return XCTFail("expected a base64 cut-off") }
        XCTAssertTrue(cut.hasPrefix("base64:"))
    }
}

final class RawProtoRendererTextFirstTests: XCTestCase {
    /// A short word that also parses as a message is shown as the word.
    func testAShortWordIsTextNotAMessage() {
        // field 1 = "hi" (which as bytes would also read as field 13 = 105).
        XCTAssertEqual(RawProtoRenderer.render(Data([0x0A, 0x02, 0x68, 0x69])), .object([(key: "1", value: .string("hi"))]))
    }

    /// A nested message whose first tag is a line feed (field 1, bytes) is a
    /// message, not text with a line break.
    func testANestedMessageStartingWithALineFeedIsAMessage() {
        let inner: [UInt8] = [0x0A, 0x03] + Array("abc".utf8)
        let outer: [UInt8] = [0x12, UInt8(inner.count)] + inner
        XCTAssertEqual(RawProtoRenderer.render(Data(outer)), .object([(key: "2", value: .object([(key: "1", value: .string("abc"))]))]))
    }
}

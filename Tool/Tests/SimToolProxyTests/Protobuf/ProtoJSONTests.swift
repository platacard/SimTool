import XCTest
@testable import SimToolProxy

final class ProtoJSONTests: XCTestCase {
    private var pool: DescriptorPool!
    private let everything = "simtool.test.v1.Everything"

    override func setUpWithError() throws {
        pool = try TestSupport.fixturePool()
    }

    /// A fixture payload made by `buf convert`, the JSON it came from and the JSON decoding it must give.
    private struct Case {
        var name: String
        var base64: String
        var type: String
        var input: String
        var decoded: String
    }

    private var cases: [Case] {
        let scalars = #"{"scalars":{"fDouble":1.5,"fFloat":2.5,"fInt32":-5,"fInt64":"-9007199254740993","fUint32":4000000000,"fUint64":"18446744073709551615","fSint32":-7,"fSint64":"-8","fFixed32":123,"fFixed64":"456","fSfixed32":-9,"fSfixed64":"-10","fBool":true,"fString":"héllo \"x\"\n","fBytes":"AAEC/w==","fKind":"KIND_B"},"kind":"KIND_A","snakeCaseField":"snake"}"#
        let collections = #"{"item":{"name":"one","qty":1},"items":[{"name":"a","qty":2},{"name":"b"},{"qty":3}],"packedInts":[1,-2,300],"unpackedInts":[4,5,6],"tags":["x","y"],"kinds":["KIND_A","KIND_B"],"itemsByName":{"k":{"name":"v","qty":9}},"namesById":{"-3":"neg"},"counts":{"true":"7"},"chosenItem":{"name":"picked","qty":8},"maybe":0,"doubles":[0.5,-1.25],"fixeds":["1","18446744073709551615"]}"#
        let wkt = #"{"createdAt":"1972-01-01T10:00:20.021Z","timeout":"1.000340012s","wDouble":1.5,"wFloat":0.25,"wInt64":"12345678901","wUint64":"18446744073709551615","wInt32":-4,"wUint32":4,"wBool":false,"wString":"wrapped","wBytes":"AQID","meta":{"a":1,"b":"two","c":[true,null],"d":{"e":2.5}},"anyValue":{"k":[1,"x"]},"list":[1,"a",null],"nothing":null,"empty":{},"mask":"fooBar,baz.quxQuux"}"#
        let wktDecoded = #"{"createdAt":"1972-01-01T10:00:20.021Z","timeout":"1.000340012s","wDouble":1.5,"wFloat":0.25,"wInt64":"12345678901","wUint64":"18446744073709551615","wInt32":-4,"wUint32":4,"wBool":false,"wString":"wrapped","wBytes":"AQID","meta":{"a":1,"b":"two","c":[true,null],"d":{"e":2.5}},"anyValue":{"k":[1,"x"]},"list":[1,"a",null],"empty":{},"mask":"fooBar,baz.quxQuux"}"#
        let wkt2 = #"{"createdAt":"2030-05-17T01:02:03Z","timeout":"-3.5s","anyValue":null,"mask":"a"}"#
        let any = #"{"packed":{"@type":"type.googleapis.com/simtool.test.v1.Item","name":"inner","qty":5},"packedTs":{"@type":"type.googleapis.com/google.protobuf.Timestamp","value":"2001-02-03T04:05:06.123456Z"}}"#
        let login = #"{"user":"alice","password":"hunter2","tokens":["t1","t2"],"pin":"1234"}"#
        let profile = #"{"name":"Alice","card":{"number":"4111"},"cards":[{"number":"1"},{"number":"2"}],"byName":{"x":{"number":"3"}},"login":{"user":"bob","password":"p"}}"#
        return [
            Case(name: "scalars", base64: Fixtures.scalarsBase64, type: everything, input: scalars, decoded: scalars),
            Case(name: "collections", base64: Fixtures.collectionsBase64, type: everything, input: collections, decoded: collections),
            Case(name: "defaults", base64: Fixtures.defaultsBase64, type: everything,
                 input: #"{"number":0,"maybe":0,"maybeStr":"","item":{},"kind":"KIND_UNSPECIFIED","scalars":{"fInt32":0,"fString":""},"itemsByName":{"":{}},"namesById":{"0":""},"counts":{"false":"0"}}"#,
                 decoded: #"{"scalars":{},"item":{},"itemsByName":{"":{}},"namesById":{"0":""},"counts":{"false":"0"},"number":0,"maybe":0,"maybeStr":""}"#),
            Case(name: "wkt", base64: Fixtures.wktBase64, type: everything, input: wkt, decoded: wktDecoded),
            // Fractions print with 0, 3, 6 or 9 digits, so "-3.5s" comes back as "-3.500s".
            Case(name: "wkt2", base64: Fixtures.wkt2Base64, type: everything, input: wkt2,
                 decoded: #"{"createdAt":"2030-05-17T01:02:03Z","timeout":"-3.500s","anyValue":null,"mask":"a"}"#),
            Case(name: "any", base64: Fixtures.anyBase64, type: everything, input: any, decoded: any),
            Case(name: "login", base64: Fixtures.sensitiveLoginBase64, type: "simtool.test.v1.Login", input: login, decoded: login),
            Case(name: "profile", base64: Fixtures.sensitiveProfileBase64, type: "simtool.test.v1.Profile", input: profile, decoded: profile),
        ]
    }

    // MARK: Fixtures

    func testDecodingEachFixtureGivesTheExpectedJSON() throws {
        for c in cases {
            let decoded = try ProtoJSON.decode(try TestSupport.data(c.base64), messageType: c.type, pool: pool)
            TestSupport.assertJSONEqual(decoded, try TestSupport.json(c.decoded), "decoding \(c.name)")
        }
    }

    func testEncodingEachFixtureJSONGivesTheFixtureBytes() throws {
        for c in cases {
            let encoded = try ProtoJSON.encode(try TestSupport.json(c.input), messageType: c.type, pool: pool)
            XCTAssertEqual(encoded, try TestSupport.data(c.base64), "encoding \(c.name)")
        }
    }

    func testDecodedJSONEncodesBackToTheSameBytes() throws {
        for c in cases {
            let bytes = try TestSupport.data(c.base64)
            let decoded = try ProtoJSON.decode(bytes, messageType: c.type, pool: pool)
            XCTAssertEqual(try ProtoJSON.encode(decoded, messageType: c.type, pool: pool), bytes, "round trip \(c.name)")
        }
    }

    func testMemberOrderFollowsDeclarationThenUnknown() throws {
        let bytes = TestSupport.bytes { w in
            w.writeField(99, varint: 7)
            w.writeField(2, varint: 1)                       // kind
            w.writeField(98, bytes: Array("abc".utf8))
            w.writeField(1, bytes: [])                        // scalars
            w.writeField(99, varint: 8)
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), ##"{"scalars":{},"kind":"KIND_A","#unknown":{"99":[7,8],"98":"abc"}}"##)
    }

    // MARK: Decoding rules

    func testUnknownFieldsInNestedMessagesAndWireTypeMismatch() throws {
        let item = TestSupport.bytes { w in
            w.writeField(1, bytes: Array("n".utf8))
            w.writeTag(50, .fixed32); w.writeFixed32(9)
        }
        let bytes = TestSupport.bytes { w in
            w.writeField(3, bytes: [UInt8](item))
            w.writeField(2, bytes: Array("oops".utf8))       // kind is an enum, a string is not valid
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), ##"{"item":{"name":"n","#unknown":{"50":9}},"#unknown":{"2":"oops"}}"##)
    }

    func testLastWinsAndMessagesMerge() throws {
        let bytes = TestSupport.bytes { w in
            w.writeField(2, varint: 1)
            w.writeField(2, varint: 2)
            w.writeField(3, bytes: TestSupport.bytes { $0.writeField(1, bytes: Array("a".utf8)) })
            w.writeField(3, bytes: TestSupport.bytes { $0.writeField(2, varint: 2) })
            w.writeField(40, bytes: Array("text".utf8))
            w.writeField(42, varint: 5)
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        // Both oneof members were sent: only the last one counts.
        XCTAssertEqual(decoded.rendered(pretty: false), #"{"kind":"KIND_B","item":{"name":"a","qty":2},"number":5}"#)
    }

    func testPackedAndUnpackedAreBothAccepted() throws {
        let bytes = TestSupport.bytes { w in
            w.writeField(5, varint: 1)                         // packed field sent unpacked
            w.writeField(5, bytes: [2, 3])                     // and packed
            w.writeField(6, bytes: [4, 5])                     // unpacked field sent packed
            w.writeField(6, varint: 6)
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), #"{"packedInts":[1,2,3],"unpackedInts":[4,5,6]}"#)
    }

    func testTruncatedPackedDataFails() {
        let bytes = TestSupport.bytes { w in w.writeField(18, bytes: [1, 2, 3]) }   // doubles need 8 bytes each
        XCTAssertThrowsError(try ProtoJSON.decode(bytes, messageType: everything, pool: pool))
    }

    func testEnumsFloatsAndSpecialDoubles() throws {
        let scalars = TestSupport.bytes { w in
            w.writeTag(1, .fixed64); w.writeFixed64(Double.nan.bitPattern)
            w.writeTag(2, .fixed32); w.writeFixed32(Float.infinity.bitPattern)
            w.writeField(16, varint: 7)                            // an enum number the descriptor lacks
        }
        let bytes = TestSupport.bytes { w in
            w.writeField(1, bytes: [UInt8](scalars))
            w.writeField(8, bytes: [1, 9])                         // repeated enum, one known and one unknown
            w.writeField(18, bytes: { var p = ProtoWriter(); p.writeFixed64((-Double.infinity).bitPattern); p.writeFixed64(1e300.bitPattern); return p.bytes }())
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false),
                       #"{"scalars":{"fDouble":"NaN","fFloat":"Infinity","fKind":7},"kinds":["KIND_A",9],"doubles":["-Infinity",1e+300]}"#)
    }

    func testIntegerWidthsAndSigns() throws {
        let scalars = TestSupport.bytes { w in
            w.writeField(3, varint: UInt64(bitPattern: -1))        // int32 sent sign-extended
            w.writeField(4, varint: UInt64(bitPattern: Int64.min))
            w.writeField(5, varint: 0x1_0000_0001)                 // uint32 truncates
            w.writeField(7, varint: 1)                             // sint32 zigzag: -1
            w.writeField(8, varint: 3)                             // sint64 zigzag: -2
        }
        let decoded = try ProtoJSON.decode(TestSupport.bytes { $0.writeField(1, bytes: [UInt8](scalars)) }, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false),
                       #"{"scalars":{"fInt32":-1,"fInt64":"-9223372036854775808","fUint32":1,"fSint32":-1,"fSint64":"-2"}}"#)
    }

    func testTimestampsAndDurations() throws {
        func timestamp(_ seconds: Int64, _ nanos: UInt64) -> ProtoJSONValue? {
            let ts = TestSupport.bytes { w in
                if seconds != 0 { w.writeField(1, varint: UInt64(bitPattern: seconds)) }
                if nanos != 0 { w.writeField(2, varint: nanos) }
            }
            let decoded = try? ProtoJSON.decode(TestSupport.bytes { $0.writeField(20, bytes: [UInt8](ts)) }, messageType: everything, pool: pool)
            return decoded?["createdAt"]
        }
        XCTAssertEqual(timestamp(0, 0), .string("1970-01-01T00:00:00Z"))
        XCTAssertEqual(timestamp(-1, 500_000_000), .string("1969-12-31T23:59:59.500Z"))
        XCTAssertEqual(timestamp(951_782_400, 1), .string("2000-02-29T00:00:00.000000001Z"))
        XCTAssertEqual(timestamp(253_402_300_799, 999_999_999), .string("9999-12-31T23:59:59.999999999Z"))
        XCTAssertEqual(timestamp(-62_135_596_800, 0), .string("0001-01-01T00:00:00Z"))
        XCTAssertEqual(timestamp(1_700_000_000, 120_000), .string("2023-11-14T22:13:20.000120Z"))
        XCTAssertNil(timestamp(253_402_300_800, 0))
        XCTAssertNil(timestamp(0, 1_000_000_000))
    }

    func testAnyWithUnknownTypeKeepsItsBytes() throws {
        let any = TestSupport.bytes { w in
            w.writeField(1, bytes: Array("type.example.com/example.v1.Mystery".utf8))
            w.writeField(2, bytes: [1, 2])
        }
        let bytes = TestSupport.bytes { $0.writeField(37, bytes: [UInt8](any)) }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), ##"{"packed":{"@type":"type.example.com/example.v1.Mystery","#value":"AQI="}}"##)
        // And the same JSON encodes back.
        XCTAssertEqual(try ProtoJSON.encode(decoded, messageType: everything, pool: pool), bytes)
    }

    func testMapEntriesLastKeyWinsAndMissingPartsAreDefaults() throws {
        let bytes = TestSupport.bytes { w in
            w.writeField(10, bytes: TestSupport.bytes { $0.writeField(1, varint: 4); $0.writeField(2, bytes: Array("a".utf8)) })
            w.writeField(10, bytes: TestSupport.bytes { $0.writeField(1, varint: 4); $0.writeField(2, bytes: Array("b".utf8)) })
            w.writeField(10, bytes: [])
            w.writeField(9, bytes: TestSupport.bytes { $0.writeField(1, bytes: Array("k".utf8)) })
        }
        let decoded = try ProtoJSON.decode(bytes, messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), #"{"itemsByName":{"k":{}},"namesById":{"4":"b","0":""}}"#)
    }

    func testBadInputs() {
        XCTAssertThrowsError(try ProtoJSON.decode(Data(), messageType: "simtool.test.v1.Nope", pool: pool))
        XCTAssertThrowsError(try ProtoJSON.decode(Data([0x0A, 0x05]), messageType: everything, pool: pool))
        XCTAssertThrowsError(try ProtoJSON.encode(.object([]), messageType: "simtool.test.v1.Nope", pool: pool))
        XCTAssertEqual(try ProtoJSON.decode(Data(), messageType: everything, pool: pool), .object([]))
    }

    // MARK: Encoding rules

    private func encode(_ text: String, type: String? = nil) throws -> [UInt8] {
        [UInt8](try ProtoJSON.encode(try TestSupport.json(text), messageType: type ?? everything, pool: pool))
    }

    private func encodeError(_ text: String, type: String? = nil, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do {
            _ = try encode(text, type: type)
            XCTFail("expected an error", file: file, line: line)
            return nil
        } catch let error as ProtoJSONError {
            return error.message
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    func testEncodeErrorsNameThePath() {
        XCTAssertEqual(encodeError(#"{"items":[{"name":"a"},{},{"pirce":1}]}"#), "body.items[2].pirce: no such field in simtool.test.v1.Item")
        XCTAssertEqual(encodeError(#"{"scalars":{"fInt32":"abc"}}"#), #"body.scalars.fInt32: expected an integer, got "abc""#)
        XCTAssertEqual(encodeError(#"{"kind":"FOO"}"#), #"body.kind: no value "FOO" in enum simtool.test.v1.Kind"#)
        XCTAssertEqual(encodeError(#"{"scalars":{"fInt32":5000000000}}"#), "body.scalars.fInt32: 5000000000 is out of range for int32")
        XCTAssertEqual(encodeError(#"{"scalars":{"fUint32":-1}}"#), "body.scalars.fUint32: -1 is out of range for uint32")
        XCTAssertEqual(encodeError(#"{"scalars":{"fInt32":1.5}}"#), "body.scalars.fInt32: expected an integer, got 1.5")
        XCTAssertEqual(encodeError(#"{"scalars":{"fBool":"true"}}"#), #"body.scalars.fBool: expected a boolean, got "true""#)
        XCTAssertEqual(encodeError(#"{"scalars":{"fString":3}}"#), "body.scalars.fString: expected a string, got 3")
        XCTAssertEqual(encodeError(#"{"scalars":{"fBytes":"@@@"}}"#), #"body.scalars.fBytes: expected a base64 string, got "@@@""#)
        XCTAssertEqual(encodeError(#"{"scalars":{"fDouble":"fast"}}"#), #"body.scalars.fDouble: expected a number, got "fast""#)
        XCTAssertEqual(encodeError(#"{"tags":"x"}"#), #"body.tags: expected an array, got "x""#)
        XCTAssertEqual(encodeError(#"{"tags":["a",1]}"#), "body.tags[1]: expected a string, got 1")
        XCTAssertEqual(encodeError(#"{"counts":{"x":"1"}}"#), #"body.counts["x"]: expected a boolean, got "x""#)
        XCTAssertEqual(encodeError(#"{"itemsByName":{"k":{"qty":"z"}}}"#), #"body.itemsByName["k"].qty: expected an integer, got "z""#)
        XCTAssertEqual(encodeError(#"{"item":[]}"#), "body.item: expected an object for simtool.test.v1.Item, got []")
        XCTAssertEqual(encodeError(#"{"createdAt":"yesterday"}"#), #"body.createdAt: invalid timestamp "yesterday""#)
        XCTAssertEqual(encodeError(#"{"timeout":"5"}"#), #"body.timeout: invalid duration "5""#)
        XCTAssertEqual(encodeError(#"{"packed":{"@type":"type.example.com/nope.Nope"}}"#),
                       ##"body.packed.@type: cannot resolve type "nope.Nope" (give "#value" as base64 to pass its bytes through)"##)
        XCTAssertEqual(encodeError(#"{"text":"a","number":1}"#), "body.number: only one member of oneof choice may be set (text is already set)")
        XCTAssertEqual(encodeError(#"{"snakeCaseField":"a","snake_case_field":"b"}"#), "body.snake_case_field: field given twice (also as snakeCaseField)")
        XCTAssertEqual(encodeError("[]"), "body: expected an object for simtool.test.v1.Everything, got []")
    }

    func testEncodeAcceptsAlternativeSpellings() throws {
        // proto field names, enum numbers, 64-bit integers as numbers or strings, URL-safe unpadded base64.
        XCTAssertEqual(try encode(#"{"scalars":{"f_int64":5,"f_uint64":"7","f_bytes":"_-8"},"kind":1}"#),
                       [0x0A, 8, 0x20, 5, 0x30, 7, 0x7A, 2, 0xFF, 0xEF, 0x10, 1])
        XCTAssertEqual(try encode(#"{"scalars":{"fInt32":"12","fSint32":1e2,"fDouble":"1.5"}}"#),
                       try encode(#"{"scalars":{"fInt32":12,"fSint32":100,"fDouble":1.5}}"#))
    }

    func testEncodeSkipsNullAndDefaultsWithImplicitPresence() throws {
        XCTAssertEqual(try encode(#"{"kind":null,"item":null,"scalars":null,"snakeCaseField":"","tags":null}"#), [])
        XCTAssertEqual(try encode(#"{"scalars":{"fInt32":0,"fString":"","fBool":false,"fBytes":"","fKind":"KIND_UNSPECIFIED","fDouble":0}}"#), [0x0A, 0])
        // Explicit presence is kept: message fields, oneof members and proto3 optional.
        XCTAssertEqual(try encode(#"{"item":{},"number":0,"maybe":0,"maybeStr":""}"#), [0x1A, 0, 0x78, 0, 0x82, 0x01, 0, 0xD0, 0x02, 0])
        XCTAssertEqual(try encode(#"{"scalars":{"fDouble":-0.0}}"#).count, 2 + 9)
    }

    func testEncodePackingFollowsTheFileAndOption() throws {
        XCTAssertEqual(try encode(#"{"packedInts":[1,2],"unpackedInts":[1,2]}"#), [0x2A, 2, 1, 2, 0x30, 1, 0x30, 2])
        XCTAssertEqual(try encode(#"{"packedInts":[]}"#), [])
        // proto2: unpacked unless [packed = true].
        XCTAssertEqual(try encode(#"{"id":0,"label":"","values":[1,2],"packedValues":[1,2],"zero":0}"#, type: "simtool.test.v1.Legacy"),
                       [0x08, 0, 0x12, 0, 0x18, 1, 0x18, 2, 0x22, 2, 1, 2, 0x28, 0])
    }

    func testEncodeMapsKeepJSONOrderAndWriteDefaults() throws {
        let bytes = try encode(#"{"namesById":{"2":"b","1":"a"},"counts":{"true":"1","false":0}}"#)
        XCTAssertEqual(bytes, [0x52, 5, 0x08, 2, 0x12, 1, 0x62, 0x52, 5, 0x08, 1, 0x12, 1, 0x61,
                               0x5A, 4, 0x08, 1, 0x10, 1, 0x5A, 4, 0x08, 0, 0x10, 0])
    }

    func testEncodeIgnoresTheUnknownMarkerAndSortsByFieldNumber() throws {
        let bytes = try encode(##"{"tags":["t"],"kind":"KIND_B","#unknown":{"99":1}}"##)
        XCTAssertEqual(bytes, [0x10, 2, 0x3A, 1, 0x74])
    }

    func testEncodeWellKnownTypes() throws {
        XCTAssertEqual(try encode(#"{"createdAt":"1970-01-01T01:00:00+01:00"}"#), [0xA2, 0x01, 0])
        let beforeEpoch = TestSupport.bytes { w in
            w.writeField(1, varint: UInt64(bitPattern: -1))
            w.writeField(2, varint: 500_000_000)
        }
        XCTAssertEqual(try encode(#"{"createdAt":"1969-12-31T23:59:59.5Z"}"#),
                       [UInt8](TestSupport.bytes { $0.writeField(20, bytes: beforeEpoch) }))
        XCTAssertEqual(try encode(#"{"timeout":"0s","wInt32":0,"wString":""}"#), [0xAA, 0x01, 0, 0xD2, 0x01, 0, 0xEA, 0x01, 0])
        XCTAssertEqual(try encode(#"{"wInt64":5}"#), [0xC2, 0x01, 2, 0x08, 5])
        XCTAssertEqual(try encode(#"{"anyValue":null}"#), [0x82, 0x02, 2, 0x08, 0])
        XCTAssertEqual(try encode(#"{"nothing":null}"#), [])
        XCTAssertEqual(try encode(#"{"nothing":"NULL_VALUE"}"#), [])
        XCTAssertEqual(try encode(#"{"mask":""}"#), [0xA2, 0x02, 0])
        XCTAssertEqual(try encode(#"{"mask":"a,bC"}"#), [0xA2, 0x02, 8, 0x0A, 1, 0x61, 0x0A, 3, 0x62, 0x5F, 0x63])
    }

    func testEncodeAnyPassThrough() throws {
        let json = ##"{"packed":{"@type":"type.example.com/example.v1.Mystery","#value":"AQI="}}"##
        let bytes = try encode(json)
        let decoded = try ProtoJSON.decode(Data(bytes), messageType: everything, pool: pool)
        XCTAssertEqual(decoded.rendered(pretty: false), json)
    }

    func testTimestampAndDurationParsing() {
        XCTAssertEqual(WellKnown.parseTimestamp("2024-02-29T12:30:45.5Z")?.nanos, 500_000_000)
        XCTAssertNil(WellKnown.parseTimestamp("2023-02-29T00:00:00Z"))
        XCTAssertNil(WellKnown.parseTimestamp("2023-13-01T00:00:00Z"))
        XCTAssertNil(WellKnown.parseTimestamp("2023-01-01T24:00:00Z"))
        XCTAssertNil(WellKnown.parseTimestamp("2023-01-01T00:00:00"))
        XCTAssertNil(WellKnown.parseTimestamp("2023-01-01T00:00:00.1234567890Z"))
        XCTAssertNil(WellKnown.parseTimestamp("0000-01-01T00:00:00Z"))
        XCTAssertNil(WellKnown.parseTimestamp("9999-12-31T23:59:59-01:00"))
        XCTAssertEqual(WellKnown.parseTimestamp("2023-01-01T00:00:00+05:30")?.seconds, 1_672_531_200 - 19_800)
        XCTAssertEqual(WellKnown.parseDuration("-1.5s")?.seconds, -1)
        XCTAssertEqual(WellKnown.parseDuration("-1.5s")?.nanos, -500_000_000)
        XCTAssertEqual(WellKnown.parseDuration("3s")?.seconds, 3)
        XCTAssertNil(WellKnown.parseDuration("1.s"))
        XCTAssertNil(WellKnown.parseDuration("s"))
        XCTAssertNil(WellKnown.parseDuration("1 s"))
        XCTAssertNil(WellKnown.parseDuration("315576000001s"))
        XCTAssertEqual(WellKnown.formatDuration(seconds: 0, nanos: -1), "-0.000000001s")
        XCTAssertNil(WellKnown.formatDuration(seconds: 1, nanos: -1))
    }
}

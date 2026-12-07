import XCTest
@testable import SimToolProxy

final class ProtoWireTests: XCTestCase {
    private func varint(_ bytes: [UInt8]) throws -> UInt64 {
        var r = ProtoReader(Data(bytes))
        return try r.readVarint()
    }

    func testVarintValues() throws {
        XCTAssertEqual(try varint([0x00]), 0)
        XCTAssertEqual(try varint([0x96, 0x01]), 150)
        XCTAssertEqual(try varint([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]), UInt64.max)
        // Non-minimal encodings are legal.
        XCTAssertEqual(try varint([0x80, 0x00]), 0)
    }

    func testVarintRejectsTruncatedAndOverlong() {
        XCTAssertThrowsError(try varint([]))
        XCTAssertThrowsError(try varint([0x80]))
        XCTAssertThrowsError(try varint([0xFF, 0xFF, 0xFF]))
        // Eleven bytes.
        XCTAssertThrowsError(try varint([UInt8](repeating: 0x80, count: 10) + [0x00]))
        // Ten bytes whose last byte overflows 64 bits.
        XCTAssertThrowsError(try varint([UInt8](repeating: 0xFF, count: 9) + [0x02]))
    }

    func testFixedAndLengthDelimitedBounds() throws {
        var r = ProtoReader(Data([1, 2, 3]))
        XCTAssertThrowsError(try r.readFixed32())
        var r64 = ProtoReader(Data([1, 2, 3, 4, 5, 6, 7]))
        XCTAssertThrowsError(try r64.readFixed64())
        var ok = ProtoReader(Data([0x78, 0x56, 0x34, 0x12]))
        XCTAssertEqual(try ok.readFixed32(), 0x12345678)
        var long = ProtoReader(Data([0x05, 0x01, 0x02]))
        XCTAssertThrowsError(try long.readLengthDelimited())
        var huge = ProtoReader(Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]))
        XCTAssertThrowsError(try huge.readLengthDelimited())
    }

    func testTags() throws {
        var r = ProtoReader(Data([0x08]))
        let tag = try r.readTag()
        XCTAssertEqual(tag.number, 1)
        XCTAssertEqual(tag.wireType, .varint)
        // Field number 0, group wire types 3 and 4, and the unassigned 6 and 7.
        for byte: UInt8 in [0x00, 0x0B, 0x0C, 0x0E, 0x0F] {
            var bad = ProtoReader(Data([byte]))
            XCTAssertThrowsError(try bad.readTag(), "tag byte \(byte)")
        }
        // Largest field number is accepted, one more is not.
        var w = ProtoWriter()
        w.writeVarint(UInt64(ProtoReader.maxFieldNumber) << 3 | 2)
        var max = ProtoReader(Data(w.bytes))
        XCTAssertEqual(try max.readTag().number, ProtoReader.maxFieldNumber)
        var over = ProtoWriter()
        over.writeVarint(UInt64(ProtoReader.maxFieldNumber + 1) << 3)
        var tooBig = ProtoReader(Data(over.bytes))
        XCTAssertThrowsError(try tooBig.readTag())
        // A tag wider than 32 bits.
        var wide = ProtoWriter()
        wide.writeVarint(1 << 40)
        var wideReader = ProtoReader(Data(wide.bytes))
        XCTAssertThrowsError(try wideReader.readTag())
    }

    func testWriterRoundTrip() throws {
        var w = ProtoWriter()
        w.writeField(1, varint: 300)
        w.writeTag(2, .fixed32)
        w.writeFixed32(7)
        w.writeTag(3, .fixed64)
        w.writeFixed64(9)
        w.writeField(4, bytes: [1, 2, 3])
        var r = ProtoReader(Data(w.bytes))
        var seen: [Int] = []
        while let (number, value) = try r.next() {
            seen.append(number)
            switch value {
            case .varint(let v): XCTAssertEqual(v, 300)
            case .fixed32(let v): XCTAssertEqual(v, 7)
            case .fixed64(let v): XCTAssertEqual(v, 9)
            case .bytes(let range): XCTAssertEqual(r.data(range), Data([1, 2, 3]))
            }
        }
        XCTAssertEqual(seen, [1, 2, 3, 4])
    }

    func testZigZag() {
        XCTAssertEqual(ProtoZigZag.encode32(-1), 1)
        XCTAssertEqual(ProtoZigZag.encode32(1), 2)
        XCTAssertEqual(ProtoZigZag.decode32(ProtoZigZag.encode32(Int32.min)), Int32.min)
        XCTAssertEqual(ProtoZigZag.decode64(ProtoZigZag.encode64(Int64.min)), Int64.min)
        XCTAssertEqual(ProtoZigZag.decode64(ProtoZigZag.encode64(-123456789012)), -123456789012)
    }

    func testReaderWindowIsClamped() {
        let r = ProtoReader(bytes: [1, 2, 3], range: 2..<99)
        XCTAssertEqual(r.end, 3)
        let empty = ProtoReader(bytes: [1], range: 5..<9)
        XCTAssertTrue(empty.isAtEnd)
    }

    // MARK: Never crash

    func testRandomBytesNeverCrashDecoderOrRenderer() throws {
        let pool = try TestSupport.fixturePool()
        var generator = TestSupport.SeededGenerator(state: 42)
        for _ in 0..<1000 {
            let length = Int.random(in: 0...80, using: &generator)
            let bytes = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            _ = try? ProtoJSON.decode(bytes, messageType: "simtool.test.v1.Everything", pool: pool)
            _ = RawProtoRenderer.render(bytes)
        }
    }

    func testMutatedFixturesNeverCrash() throws {
        let pool = try TestSupport.fixturePool()
        var generator = TestSupport.SeededGenerator(state: 7)
        let samples = [Fixtures.scalarsBase64, Fixtures.collectionsBase64, Fixtures.wktBase64, Fixtures.anyBase64]
        for sample in samples {
            let original = [UInt8](try TestSupport.data(sample))
            for _ in 0..<250 {
                var bytes = original
                for _ in 0..<Int.random(in: 1...4, using: &generator) {
                    guard !bytes.isEmpty else { break }
                    let index = Int.random(in: 0..<bytes.count, using: &generator)
                    bytes[index] = UInt8.random(in: 0...255, using: &generator)
                }
                if Bool.random(using: &generator), !bytes.isEmpty { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &generator)) }
                _ = try? ProtoJSON.decode(Data(bytes), messageType: "simtool.test.v1.Everything", pool: pool)
                _ = RawProtoRenderer.render(Data(bytes))
            }
        }
    }

    func testRandomDescriptorSetsNeverCrash() throws {
        var generator = TestSupport.SeededGenerator(state: 99)
        let original = [UInt8](try TestSupport.data(Fixtures.descriptorSetBase64))
        for _ in 0..<200 {
            var bytes = original
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let index = Int.random(in: 0..<bytes.count, using: &generator)
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = try? DescriptorPool(descriptorSets: [Data(bytes)])
            _ = try? DescriptorPool(descriptorSets: [Data(bytes.prefix(Int.random(in: 0..<bytes.count, using: &generator)))])
        }
    }

    func testDeepNestingIsRejectedNotCrashed() throws {
        let pool = try TestSupport.fixturePool()
        var nested = Data()
        for _ in 0..<300 {
            var w = ProtoWriter()
            w.writeField(39, bytes: [UInt8](nested))
            nested = Data(w.bytes)
        }
        XCTAssertThrowsError(try ProtoJSON.decode(nested, messageType: "simtool.test.v1.Everything", pool: pool))
        XCTAssertNotNil(RawProtoRenderer.render(nested))
        var json = ProtoJSONValue.object([])
        for _ in 0..<300 { json = .object([("child", json)]) }
        XCTAssertThrowsError(try ProtoJSON.encode(json, messageType: "simtool.test.v1.Everything", pool: pool))
    }
}

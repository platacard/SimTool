import Foundation
import XCTest
@testable import SimToolProxy

/// Test helpers shared by the protobuf tests.
enum TestSupport {
    static func fixturePool() throws -> DescriptorPool {
        let set = try XCTUnwrap(Data(base64Encoded: Fixtures.descriptorSetBase64))
        return try DescriptorPool(descriptorSets: [set])
    }

    static func data(_ base64: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: base64))
    }

    static func json(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> ProtoJSONValue {
        do {
            return try ProtoJSONValue.parse(text)
        } catch {
            XCTFail("test JSON does not parse: \(error)", file: file, line: line)
            throw error
        }
    }

    /// Objects with their members sorted by key, so values compare regardless of member order.
    static func canonical(_ value: ProtoJSONValue) -> ProtoJSONValue {
        switch value {
        case .array(let items): return .array(items.map(canonical))
        case .object(let members): return .object(members.map { ($0.key, canonical($0.value)) }.sorted { $0.0 < $1.0 })
        default: return value
        }
    }

    static func assertJSONEqual(_ actual: ProtoJSONValue, _ expected: ProtoJSONValue, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(canonical(actual).rendered(pretty: true), canonical(expected).rendered(pretty: true), message, file: file, line: line)
    }

    /// A FileDescriptorSet with the given files, each holding the named empty messages.
    static func descriptorSet(files: [(name: String, package: String, messages: [String])]) -> Data {
        var set = ProtoWriter()
        for file in files {
            var f = ProtoWriter()
            f.writeField(1, bytes: Array(file.name.utf8))
            f.writeField(2, bytes: Array(file.package.utf8))
            for message in file.messages {
                var m = ProtoWriter()
                m.writeField(1, bytes: Array(message.utf8))
                f.writeField(4, bytes: m.bytes)
            }
            set.writeField(1, bytes: f.bytes)
        }
        return Data(set.bytes)
    }

    /// Small deterministic generator for reproducible fuzzing.
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var x = state
            x ^= x >> 33
            x = x &* 0xff51afd7ed558ccd
            x ^= x >> 33
            return x
        }
    }

    static func bytes(_ build: (inout ProtoWriter) -> Void) -> Data {
        var w = ProtoWriter()
        build(&w)
        return Data(w.bytes)
    }
}

extension ProtoWriter {
    mutating func writeField(_ number: Int, bytes data: Data) {
        writeField(number, bytes: [UInt8](data))
    }
}

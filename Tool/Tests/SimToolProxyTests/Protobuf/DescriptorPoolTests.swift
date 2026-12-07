import XCTest
@testable import SimToolProxy

final class DescriptorPoolTests: XCTestCase {
    private var pool: DescriptorPool!

    override func setUpWithError() throws {
        pool = try TestSupport.fixturePool()
    }

    func testMessagesAndFields() throws {
        let everything = try XCTUnwrap(pool.message("simtool.test.v1.Everything"))
        XCTAssertEqual(everything.name, "Everything")
        XCTAssertEqual(everything.syntax, "proto3")
        let snake = try XCTUnwrap(everything.field(number: 17))
        XCTAssertEqual(snake.name, "snake_case_field")
        XCTAssertEqual(snake.jsonName, "snakeCaseField")
        XCTAssertTrue(snake.hasImplicitPresence)
        XCTAssertTrue(everything.field(jsonOrProtoName: "snakeCaseField") === snake)
        XCTAssertTrue(everything.field(jsonOrProtoName: "snake_case_field") === snake)
        XCTAssertNil(everything.field(jsonOrProtoName: "nope"))
        XCTAssertEqual(try XCTUnwrap(everything.field(number: 4)).typeName, "simtool.test.v1.Item")
        XCTAssertEqual(try XCTUnwrap(everything.field(number: 4)).label, .repeated)
        XCTAssertEqual(try XCTUnwrap(everything.field(number: 1)).type, .message)
        XCTAssertNil(pool.message("simtool.test.v1.Missing"))
        XCTAssertGreaterThan(pool.messageCount, 20)
        // Well-known types come along with the set.
        XCTAssertNotNil(pool.message("google.protobuf.Timestamp"))
    }

    func testPackingAndPresence() throws {
        let everything = try XCTUnwrap(pool.message("simtool.test.v1.Everything"))
        XCTAssertTrue(try XCTUnwrap(everything.field(number: 5)).isPacked)
        XCTAssertFalse(try XCTUnwrap(everything.field(number: 6)).isPacked)
        XCTAssertFalse(try XCTUnwrap(everything.field(number: 7)).isPacked)
        let maybe = try XCTUnwrap(everything.field(number: 15))
        XCTAssertTrue(maybe.proto3Optional)
        XCTAssertFalse(maybe.hasImplicitPresence)
        let text = try XCTUnwrap(everything.field(number: 40))
        XCTAssertNotNil(text.oneofIndex)
        XCTAssertFalse(text.hasImplicitPresence)
        XCTAssertEqual(everything.oneofNames.contains("choice"), true)
        let legacy = try XCTUnwrap(pool.message("simtool.test.v1.Legacy"))
        XCTAssertEqual(legacy.syntax, "proto2")
        XCTAssertFalse(try XCTUnwrap(legacy.field(number: 3)).isPacked)
        XCTAssertTrue(try XCTUnwrap(legacy.field(number: 4)).isPacked)
        XCTAssertEqual(try XCTUnwrap(legacy.field(number: 2)).defaultValue, "none")
    }

    func testMapEntriesAndNestedMessages() throws {
        let entry = try XCTUnwrap(pool.message("simtool.test.v1.Everything.ItemsByNameEntry"))
        XCTAssertTrue(entry.isMapEntry)
        XCTAssertEqual(entry.field(number: 1)?.type, .string)
        XCTAssertEqual(entry.field(number: 2)?.typeName, "simtool.test.v1.Item")
        let field = try XCTUnwrap(pool.message("simtool.test.v1.Everything")?.field(number: 9))
        XCTAssertEqual(field.typeName, "simtool.test.v1.Everything.ItemsByNameEntry")
        XCTAssertFalse(try XCTUnwrap(pool.message("simtool.test.v1.Item")).isMapEntry)
    }

    func testEnums() throws {
        let kind = try XCTUnwrap(pool.enumType("simtool.test.v1.Kind"))
        XCTAssertEqual(kind.values.map(\.name), ["KIND_UNSPECIFIED", "KIND_A", "KIND_B"])
        XCTAssertEqual(kind.number(forName: "KIND_B"), 2)
        XCTAssertEqual(kind.name(forNumber: 1), "KIND_A")
        XCTAssertNil(kind.name(forNumber: 9))
        // An enum nested in a message.
        XCTAssertNotNil(pool.enumType("simtool.test.v1.Mark.Kind"))
    }

    func testMethodsByPathAndStreamingFlags() throws {
        XCTAssertEqual(pool.methodCount, 5)
        let signIn = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/SignIn"))
        XCTAssertEqual(signIn.inputType, "simtool.test.v1.Login")
        XCTAssertEqual(signIn.outputType, "simtool.test.v1.Profile")
        XCTAssertFalse(signIn.clientStreaming)
        XCTAssertFalse(signIn.serverStreaming)
        XCTAssertFalse(signIn.options.isEmpty)
        XCTAssertEqual(signIn.path, "/simtool.test.v1.Auth/SignIn")
        let watch = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/Watch"))
        XCTAssertFalse(watch.clientStreaming)
        XCTAssertTrue(watch.serverStreaming)
        XCTAssertTrue(watch.options.isEmpty)
        let upload = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/Upload"))
        XCTAssertTrue(upload.clientStreaming)
        XCTAssertFalse(upload.serverStreaming)
        let chat = try XCTUnwrap(pool.method(path: "/simtool.test.v1.Auth/Chat"))
        XCTAssertTrue(chat.clientStreaming)
        XCTAssertTrue(chat.serverStreaming)
        XCTAssertNil(pool.method(path: "/simtool.test.v1.Auth/Nope"))
        XCTAssertNil(pool.method(path: "simtool.test.v1.Auth/SignIn"))
    }

    func testGlobMatching() {
        func paths(_ glob: String) -> [String] { pool.methods(matching: glob).map(\.path).sorted() }
        XCTAssertEqual(paths("/simtool.test.v1.Auth/*").count, 5)
        XCTAssertEqual(paths("*"), pool.methods(matching: "/*").map(\.path).sorted())
        XCTAssertEqual(paths("*/Watch"), ["/simtool.test.v1.Auth/Watch"])
        XCTAssertEqual(paths("/simtool.test.v1.Auth/S*n"), ["/simtool.test.v1.Auth/SignIn"])
        XCTAssertEqual(paths("/simtool.*.Auth/C*t"), ["/simtool.test.v1.Auth/Chat"])
        XCTAssertEqual(paths("/simtool.test.v1.Auth/Chat"), ["/simtool.test.v1.Auth/Chat"])
        XCTAssertEqual(paths("/simtool.test.v1.Auth/Cha"), [])
        XCTAssertEqual(paths("/other.Service/*"), [])
        // Only `*` is special.
        XCTAssertEqual(paths("/simtool.test.v1.Auth/Ch?t"), [])
        XCTAssertEqual(paths("/simtool.test.v1.Auth/[CW]*"), [])
        XCTAssertTrue(DescriptorPool.globMatches(Array("a**b".utf8), Array("ab".utf8)))
        XCTAssertFalse(DescriptorPool.globMatches(Array("a*b".utf8), Array("abc".utf8)))
    }

    func testExtensionLookup() throws {
        let field = try XCTUnwrap(pool.extensionDeclaration("simtool.test.v1.field_mark"))
        XCTAssertEqual(field.extendee, "google.protobuf.FieldOptions")
        XCTAssertEqual(field.number, 90001)
        XCTAssertEqual(pool.extensionDeclaration("simtool.test.v1.message_mark")?.extendee, "google.protobuf.MessageOptions")
        XCTAssertEqual(pool.extensionDeclaration("simtool.test.v1.method_mark")?.extendee, "google.protobuf.MethodOptions")
        let nested = try XCTUnwrap(pool.extensionDeclaration("simtool.test.v1.Holder.nested_mark"))
        XCTAssertEqual(nested.number, 90002)
        XCTAssertNil(pool.extensionDeclaration("simtool.test.v1.nope"))
    }

    func testFieldOptionsBytesAreKept() throws {
        let password = try XCTUnwrap(pool.message("simtool.test.v1.Login")?.field(number: 2))
        XCTAssertFalse(password.options.isEmpty)
        XCTAssertTrue(try XCTUnwrap(pool.message("simtool.test.v1.Login")?.field(number: 1)).options.isEmpty)
        XCTAssertFalse(try XCTUnwrap(pool.message("simtool.test.v1.Card")).options.isEmpty)
    }

    func testJSONNameComputation() {
        XCTAssertEqual(DescriptorPool.defaultJSONName("foo_bar_baz"), "fooBarBaz")
        XCTAssertEqual(DescriptorPool.defaultJSONName("foo"), "foo")
        XCTAssertEqual(DescriptorPool.defaultJSONName("foo__bar"), "fooBar")
        XCTAssertEqual(DescriptorPool.defaultJSONName("foo_1bar"), "foo1bar")
        XCTAssertEqual(DescriptorPool.defaultJSONName("Foo_bar"), "FooBar")
    }

    func testDuplicateFullNamesKeepTheFirstAndWarn() throws {
        let first = TestSupport.descriptorSet(files: [("a.proto", "p", ["M", "N"])])
        let second = TestSupport.descriptorSet(files: [("b.proto", "p", ["M", "O"])])
        let merged = try DescriptorPool(descriptorSets: [first, second])
        XCTAssertEqual(merged.warnings, ["duplicate message p.M ignored"])
        XCTAssertNotNil(merged.message("p.N"))
        XCTAssertNotNil(merged.message("p.O"))
        XCTAssertEqual(merged.messageCount, 3)
    }

    func testTheSameFileTwiceIsNotAWarning() throws {
        let set = try TestSupport.data(Fixtures.descriptorSetBase64)
        let twice = try DescriptorPool(descriptorSets: [set, set])
        XCTAssertEqual(twice.warnings, [])
        XCTAssertEqual(twice.messageCount, pool.messageCount)
    }

    func testBufImageWithExtraFieldsIsAccepted() throws {
        var image = ProtoWriter()
        image.writeRaw(TestSupport.descriptorSet(files: [("a.proto", "p", ["M"])]).map { $0 })
        image.writeField(8, bytes: [1, 2, 3])   // a field a plain FileDescriptorSet does not have
        image.writeField(2, varint: 5)
        let imagePool = try DescriptorPool(descriptorSets: [Data(image.bytes)])
        XCTAssertNotNil(imagePool.message("p.M"))
    }

    func testMalformedSetThrows() {
        XCTAssertThrowsError(try DescriptorPool(descriptorSets: [Data([0x0A, 0x05, 0x01])]))
        XCTAssertNoThrow(try DescriptorPool(descriptorSets: []))
        XCTAssertNoThrow(try DescriptorPool(descriptorSets: [Data()]))
    }
}

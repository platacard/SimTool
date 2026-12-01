import CoreVideo
import XCTest
@testable import SimToolStream

final class AnnexBReaderTests: XCTestCase {
    let sps = Data([0x67, 0x42, 0x00, 0x1F])
    let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    let idr = Data([0x65, 0x88, 0x84, 0x00, 0x10])

    func stream(_ units: [Data], longStartCodes: Bool = true) -> Data {
        units.reduce(into: Data()) { stream, unit in
            stream.append(contentsOf: longStartCodes ? [0, 0, 0, 1] : [0, 0, 1])
            stream.append(unit)
        }
    }

    func testSplitsUnitsHoweverThePipeCutsThem() {
        let bytes = stream([sps, pps, idr]) + stream([idr], longStartCodes: false)
        for cut in 1..<bytes.count {
            var reader = AnnexBReader()
            var units = reader.feed(bytes.prefix(cut)) + reader.feed(bytes.dropFirst(cut))
            if let tail = reader.flush() { units.append(tail) }
            XCTAssertEqual(units, [sps, pps, idr, idr], "cut at \(cut)")
        }
    }

    func testTheLastUnitWaitsForTheNextStartCodeOrAFlush() {
        var reader = AnnexBReader()
        XCTAssertEqual(reader.feed(stream([sps, pps])), [sps])
        XCTAssertEqual(reader.flush(), pps)
        XCTAssertNil(reader.flush())
    }

    func testGroupsUnitsIntoPictures() {
        var assembler = AccessUnitAssembler()
        let slice = Data([0x41, 0x9A, 0x00])
        var pictures: [AccessUnitAssembler.AccessUnit] = []
        // The second slice goes on from a later macroblock: the same picture.
        let rest = Data([0x41, 0x40])
        for unit in [Data([0x09, 0x10]), sps, pps, idr, Data([0x09, 0x30]), slice, rest, Data([0x41, 0x80])] {
            if let picture = assembler.feed(unit) { pictures.append(picture) }
        }
        if let last = assembler.flush() { pictures.append(last) }
        XCTAssertEqual(pictures.count, 3)
        XCTAssertEqual(pictures[0], AccessUnitAssembler.AccessUnit(units: [idr], sps: sps, pps: pps, isKeyframe: true))
        XCTAssertEqual(pictures[1].units, [slice, rest])
        XCTAssertFalse(pictures[1].isKeyframe)
        // A slice that starts at the first macroblock again starts the next picture.
        XCTAssertEqual(pictures[2].units, [Data([0x41, 0x80])])
    }

    func testAVCCPutsTheLengthBeforeEachUnit() {
        XCTAssertEqual(AccessUnitAssembler.avcc([Data([0xAA]), Data([0xBB, 0xCC])]), Data([0, 0, 0, 1, 0xAA, 0, 0, 0, 2, 0xBB, 0xCC]))
    }

    func testReadsLengthPrefixedJPEGs() throws {
        var reader = LengthPrefixedFrameReader()
        let bytes = Data([0, 0, 0, 2, 0xFF, 0xD8, 0, 0, 0, 1, 0xEE])
        XCTAssertEqual(try reader.feed(bytes.prefix(5)), [])
        XCTAssertEqual(try reader.feed(bytes.dropFirst(5)), [Data([0xFF, 0xD8]), Data([0xEE])])
        var broken = LengthPrefixedFrameReader()
        XCTAssertThrowsError(try broken.feed(Data([0xFF, 0xFF, 0xFF, 0xFF])))
    }
}

final class DeviceVideoTests: XCTestCase {
    func testReadsHowAXeSaysToTurnTheNativePicture() {
        XCTAssertEqual(DeviceVideoCapture.rotation(fromStatus: "Physical H.264 stream negotiated 1260 × 2736 at 60 FPS. Frames are upright for the current interface orientation.\n"), 0)
        XCTAssertEqual(DeviceVideoCapture.rotation(fromStatus: "Physical H.264 stream negotiated 2752 × 2064 at 60 FPS. Frames use the display's native orientation. Rotate them 90° clockwise to show the current interface upright.\n"), 90)
        XCTAssertNil(DeviceVideoCapture.rotation(fromStatus: "Frames use the display's native orientation. AXe could not confirm the interface orientation at the start of the stream."))
    }

    func testAsksAXeForTheNativeStreamOrTheScreenshotOne() {
        XCTAssertEqual(DeviceVideoCapture.arguments(udid: "U", source: .native), ["stream-video", "--udid", "U", "--format", "h264"])
        XCTAssertEqual(DeviceVideoCapture.arguments(udid: "U", source: .screenshots).prefix(5), ["stream-video", "--udid", "U", "--format", "raw"])
    }

    func testTurnsAPictureAQuarterClockwise() throws {
        let source = try XCTUnwrap(DeviceFrames.makeBuffer(width: 4, height: 2))
        CVPixelBufferLockBaseAddress(source, [])
        // The top-left pixel red, the rest black.
        let base = CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to: UInt8.self)
        for row in 0..<2 { for column in 0..<4 { let at = base + row * CVPixelBufferGetBytesPerRow(source) + column * 4; at[0] = 0; at[1] = 0; at[2] = 0; at[3] = 255 } }
        base[2] = 255
        CVPixelBufferUnlockBaseAddress(source, [])
        let turned = try XCTUnwrap(DeviceFrames.rotated(source, clockwise: 90))
        XCTAssertEqual(CVPixelBufferGetWidth(turned), 2)
        XCTAssertEqual(CVPixelBufferGetHeight(turned), 4)
        CVPixelBufferLockBaseAddress(turned, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(turned, .readOnly) }
        let out = CVPixelBufferGetBaseAddress(turned)!.assumingMemoryBound(to: UInt8.self)
        // Turned clockwise, the top-left corner lands at the top-right.
        XCTAssertEqual(out[4 + 2], 255)
        XCTAssertEqual(out[2], 0)
        XCTAssertTrue(DeviceFrames.rotated(source, clockwise: 0) === source)
    }

    // A device codes its screen in whole macroblocks without saying so in the
    // SPS: the screen is the top-left part, the rest black.
    func testCutsAPictureToTheScreenAtItsTopLeft() throws {
        let source = try XCTUnwrap(DeviceFrames.makeBuffer(width: 8, height: 6))
        CVPixelBufferLockBaseAddress(source, [])
        let base = CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(source)
        for y in 0..<6 { for x in 0..<8 { (base + y * row + x * 4)[2] = UInt8(y * 10 + x) } }
        CVPixelBufferUnlockBaseAddress(source, [])
        let cut = try XCTUnwrap(FrameCropper().crop(source, to: CGRect(x: 0, y: 0, width: 5, height: 4)))
        XCTAssertEqual(CVPixelBufferGetWidth(cut), 5)
        XCTAssertEqual(CVPixelBufferGetHeight(cut), 4)
        CVPixelBufferLockBaseAddress(cut, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(cut, .readOnly) }
        let out = CVPixelBufferGetBaseAddress(cut)!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual((out + 3 * CVPixelBufferGetBytesPerRow(cut) + 4 * 4)[2], 34)
        XCTAssertTrue(FrameCropper().crop(source, to: CGRect(x: 0, y: 0, width: 9, height: 4)) === source, "a rect that does not fit leaves the picture")
    }

    /// The H.264 SimTool's own encoder makes, written as Annex B the way AXe
    /// writes a device's, read back into pictures of the size it was made at —
    /// a size that is not whole macroblocks, as an iPhone's screen is not, so
    /// the decoder has to crop what the SPS says is padding.
    func testDecodesAnAnnexBStreamBackIntoPictures() throws {
        let encoder = H264Encoder(fps: 30, bitrate: 2_000_000, maxDimension: 0)
        let lock = NSLock()
        var encoded: [H264Encoder.Encoded] = []
        encoder.onEncoded = { frame in lock.withLock { encoded.append(frame) } }
        let picture = try XCTUnwrap(DeviceFrames.makeBuffer(width: 322, height: 646))
        for index in 0..<4 {
            let done = expectation(description: "frame \(index)")
            encoder.encode(picture, forceKeyframe: index == 0) { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        encoder.stop()
        let frames = lock.withLock { encoded }
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        let parameterSets = try XCTUnwrap(frames.first?.description.flatMap(Self.parameterSets))
        var annexB = Data()
        for (index, frame) in frames.enumerated() {
            if index == 0 {
                for set in [parameterSets.sps, parameterSets.pps] { annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(set) }
            }
            for unit in Self.units(ofAVCC: frame.avcc) { annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(unit) }
        }

        var reader = AnnexBReader()
        var assembler = AccessUnitAssembler()
        let decoder = H264AccessUnitDecoder()
        var decoded: [CVPixelBuffer] = []
        var units = reader.feed(annexB)
        if let tail = reader.flush() { units.append(tail) }
        for unit in units {
            if let finished = assembler.feed(unit), let image = try decoder.decode(finished) { decoded.append(image) }
        }
        if let last = assembler.flush(), let image = try decoder.decode(last) { decoded.append(image) }
        XCTAssertEqual(decoded.count, frames.count)
        XCTAssertEqual(decoded.map(CVPixelBufferGetWidth), Array(repeating: 322, count: decoded.count))
        XCTAssertEqual(decoded.map(CVPixelBufferGetHeight), Array(repeating: 646, count: decoded.count))
        XCTAssertEqual(decoded.first.map(CVPixelBufferGetPixelFormatType), kCVPixelFormatType_32BGRA)
    }

    /// An avcC record's SPS and PPS.
    static func parameterSets(_ avcC: Data) -> (sps: Data, pps: Data)? {
        let bytes = [UInt8](avcC)
        guard bytes.count > 8, bytes[5] & 0x1F >= 1 else { return nil }
        var at = 6
        let spsLength = Int(bytes[at]) << 8 | Int(bytes[at + 1])
        at += 2
        let sps = Data(bytes[at..<(at + spsLength)])
        at += spsLength
        guard bytes[at] >= 1 else { return nil }
        at += 1
        let ppsLength = Int(bytes[at]) << 8 | Int(bytes[at + 1])
        at += 2
        return (sps, Data(bytes[at..<(at + ppsLength)]))
    }

    static func units(ofAVCC data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var units: [Data] = []
        var at = 0
        while at + 4 <= bytes.count {
            let length = Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
            at += 4
            units.append(Data(bytes[at..<min(bytes.count, at + length)]))
            at += length
        }
        return units
    }
}

// Paused, the device stops sending its screen: AXe's stream ends and is not started again until the
// picture is on, and then only once the device has let the old one go.
final class DeviceVideoPauseTests: XCTestCase {
    func testAPauseEndsTheStreamForGoodAndAResumeStartsItOnceTheOldOneIsGone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let heard = directory.appendingPathComponent("heard")
        let axe = directory.appendingPathComponent("axe")
        // A stream that takes a moment to let go once interrupted, as a device does.
        try """
        #!/bin/bash
        echo "start $1" >> '\(heard.path)'
        trap 'sleep 0.6; echo "released" >> "\(heard.path)"; exit 0' INT
        while true; do sleep 0.05; done
        """.write(to: axe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: axe.path)
        func lines() -> [String] {
            ((try? String(contentsOf: heard, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func waitFor(_ expected: [String], _ what: String) {
            let deadline = Date().addingTimeInterval(10)
            while lines() != expected && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            XCTAssertEqual(lines(), expected, what)
        }

        let capture = DeviceVideoCapture(locateAxe: { axe })
        defer { capture.stop() }
        capture.start(deviceUDID: "00008150-000A1B2C3D4E5F60", preferNative: true) { _, _, _ in }
        waitFor(["start stream-video"], "the stream starts")
        XCTAssertFalse(capture.isPaused)

        XCTAssertTrue(capture.setPaused(true))
        XCTAssertFalse(capture.setPaused(true), "pausing a paused picture changes nothing")
        XCTAssertTrue(capture.isPaused)
        waitFor(["start stream-video", "released"], "the stream ends")
        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertEqual(lines(), ["start stream-video", "released"], "a paused stream is not started again")

        // Resumed at once after another pause: the new stream waits for the old one to let go.
        XCTAssertTrue(capture.setPaused(false))
        waitFor(["start stream-video", "released", "start stream-video"], "the stream starts again")
        XCTAssertTrue(capture.setPaused(true))
        XCTAssertTrue(capture.setPaused(false))
        waitFor(["start stream-video", "released", "start stream-video", "released", "start stream-video"],
                "a resume waits for the stream a pause ended")
    }
}

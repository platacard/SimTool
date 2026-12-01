import CoreVideo
import VideoToolbox
import XCTest
@testable import SimToolStream

final class H264EncoderTests: XCTestCase {
    func testDownscalesLongestSideToCapPreservingAspect() {
        let size = H264Encoder.encodeSize(sourceWidth: 1206, sourceHeight: 2622, maxDimension: 1280)
        XCTAssertEqual(max(size.width, size.height), 1280, "longest side should be clamped to the cap")
        XCTAssertEqual(size.width % 2, 0, "width must be even for 4:2:0 H.264")
        XCTAssertEqual(size.height % 2, 0, "height must be even for 4:2:0 H.264")
        let sourceAspect = 1206.0 / 2622.0
        let targetAspect = Double(size.width) / Double(size.height)
        XCTAssertEqual(targetAspect, sourceAspect, accuracy: 0.01, "aspect ratio must be preserved")
    }

    func testDownscaleHandlesLandscape() {
        let size = H264Encoder.encodeSize(sourceWidth: 2622, sourceHeight: 1206, maxDimension: 1280)
        XCTAssertEqual(max(size.width, size.height), 1280)
        XCTAssertEqual(size.width % 2, 0)
        XCTAssertEqual(size.height % 2, 0)
    }

    func testSmallSourceIsNotUpscaledButForcedEven() {
        let size = H264Encoder.encodeSize(sourceWidth: 801, sourceHeight: 601, maxDimension: 1280)
        XCTAssertEqual(size.width, 800)
        XCTAssertEqual(size.height, 600)
    }

    func testZeroCapKeepsSourceEven() {
        let size = H264Encoder.encodeSize(sourceWidth: 1207, sourceHeight: 2623, maxDimension: 0)
        XCTAssertEqual(size.width, 1206)
        XCTAssertEqual(size.height, 2622)
    }

    /// The callers send the next frame only after the previous one comes out. The software
    /// encoder holds frames back until more arrive, so without a flush the stream stops after
    /// its first frame (a black viewer in a VM, where the software encoder is the one that works).
    func testSoftwareEncoderDeliversAFrameWithoutWaitingForTheNext() throws {
        H264Encoder.firstKind = .software
        defer {
            H264Encoder.firstKind = .lowLatency
        }
        let encoder = H264Encoder(fps: 30, bitrate: 2_000_000, maxDimension: 640)
        let encoded = expectation(description: "the frame comes out")
        encoded.assertForOverFulfill = false
        encoder.onEncoded = { _ in
            encoded.fulfill()
        }
        let done = expectation(description: "the encode completes")

        encoder.encode(try makeFrame(width: 1206, height: 2622)) {
            done.fulfill()
        }

        wait(for: [encoded, done], timeout: 5)
        encoder.stop()
    }

    /// `stop()` invalidates the session while frames may still be in flight; their callbacks
    /// must not wait for the lock `stop()` holds.
    func testStopWithAFrameInFlightReturns() throws {
        let encoder = H264Encoder(fps: 30, bitrate: 2_000_000, maxDimension: 640)
        let frame = try makeFrame(width: 1206, height: 2622)
        for _ in 0..<5 {
            encoder.encode(frame)
        }
        let stopped = expectation(description: "stop returns")

        DispatchQueue.global().async {
            encoder.stop()
            stopped.fulfill()
        }

        wait(for: [stopped], timeout: 5)
    }

    func testEncoderKindsFallBackInOrder() {
        XCTAssertEqual(H264Encoder.EncoderKind.lowLatency.next, .standard)
        XCTAssertEqual(H264Encoder.EncoderKind.standard.next, .software)
        XCTAssertNil(H264Encoder.EncoderKind.software.next)
        XCTAssertFalse(H264Encoder.EncoderKind.lowLatency.flushesEachFrame)
        XCTAssertTrue(H264Encoder.EncoderKind.standard.flushesEachFrame)
        XCTAssertTrue(H264Encoder.EncoderKind.software.flushesEachFrame)
    }

    private func makeFrame(width: Int, height: Int) throws -> CVPixelBuffer {
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
        return try XCTUnwrap(buffer)
    }
}

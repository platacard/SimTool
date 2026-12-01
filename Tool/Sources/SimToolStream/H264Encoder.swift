import CoreMedia
import CoreVideo
import Foundation
import SimToolCore
import VideoToolbox

public final class H264Encoder: @unchecked Sendable {
    public struct Encoded: Sendable {
        public let description: Data?
        public let kind: Kind
        public let avcc: Data

        public enum Kind: Sendable { case keyframe, delta }
    }

    public var onEncoded: (@Sendable (Encoded) -> Void)?

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var pool: CVPixelBufferPool?
    private var transferSession: VTPixelTransferSession?
    /// Encoded (downscaled) output dimensions for the compression session and pixel pool.
    private var width: Int32 = 0
    private var height: Int32 = 0
    /// Source pixel-buffer dimensions, tracked to detect rotations/resizes that require a rebuild.
    private var sourceWidth = 0
    private var sourceHeight = 0
    private let fps: Int32
    private var bitrate: Int
    /// The frame rate the rate control plans for; `fps` until a paced stream sets it.
    private var expectedFrameRate: Double
    /// Longest-side cap for the encoded stream. The simulator framebuffer is full retina
    /// (e.g. 1206×2622) but the viewer paints it small, so encoding at a cap of ~1280 cuts encode
    /// latency, decode cost, and bandwidth with no visible loss at fit scale. `0` disables scaling.
    private var maxDimension: Int
    private let stateQueue = DispatchQueue(label: "simtool.h264.state")
    private var emittedDescription = false
    private var frameCount: Int64 = 0
    /// The kind of the current session, `nil` before there is one. Under `lock`.
    private var kind: EncoderKind?
    /// Guards `failedFrames` and `needsRebuild`. The encoder's callback takes only this lock:
    /// `stop()` and `rebuildSession()` invalidate a session while they hold `lock`, and the
    /// invalidation delivers the frames still in flight to the callback.
    private let failureLock = NSLock()
    /// Frames the session failed one after another; a good frame resets it.
    private var failedFrames = 0
    /// The next `encode` builds a new session, of the next kind.
    private var needsRebuild = false

    /// The encoders to try, best first. A macOS VM guest can list a paravirtual hardware
    /// encoder that creates a session but fails every frame (-12908) when the host does not
    /// back it: a kind that fails `failuresBeforeFallback` frames in a row is not used again
    /// in this process, and the next kind takes over.
    enum EncoderKind: Int, Comparable, CustomStringConvertible {
        /// Hardware only: the lowest delay and almost no CPU.
        case lowLatency
        /// What the system picks: hardware on most Macs.
        case standard
        /// Software only: always there, costs CPU.
        case software

        var next: EncoderKind? {
            EncoderKind(rawValue: rawValue + 1)
        }

        /// Whether frames must be flushed one by one. The callers send the next frame only
        /// after the previous one comes out, and only the low-latency encoder never holds a
        /// frame back. Without the flush the stream stops after its first frame.
        var flushesEachFrame: Bool {
            self != .lowLatency
        }

        var specification: CFDictionary? {
            switch self {
            case .lowLatency:
                return [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!] as CFDictionary
            case .standard:
                return nil
            case .software:
                return [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanFalse!] as CFDictionary
            }
        }

        var description: String {
            switch self {
            case .lowLatency:
                return "low-latency"
            case .standard:
                return "default"
            case .software:
                return "software"
            }
        }

        static func < (lhs: EncoderKind, rhs: EncoderKind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    static let failuresBeforeFallback = 3
    private static let firstKindLock = NSLock()
    private nonisolated(unsafe) static var firstKindValue = EncoderKind.lowLatency

    /// The best kind not yet failed in this process; every new session starts from it.
    static var firstKind: EncoderKind {
        get {
            firstKindLock.withLock { firstKindValue }
        }
        set {
            firstKindLock.withLock { firstKindValue = newValue }
        }
    }

    /// Moves the process past `failed`, unless another encoder already did.
    private static func skip(_ failed: EncoderKind) {
        guard let next = failed.next else {
            return
        }
        firstKindLock.withLock { firstKindValue = max(firstKindValue, next) }
    }

    public init(fps: Int = 60, bitrate: Int = 6_000_000, maxDimension: Int = 1280) {
        self.fps = Int32(fps)
        self.bitrate = bitrate
        self.expectedFrameRate = Double(fps)
        self.maxDimension = maxDimension
    }

    /// Aims the encoder at another bitrate from the next frame on.
    public func setBitrate(_ value: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard value != bitrate else { return }
        bitrate = value
        if let session {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: value))
        }
    }

    /// Tells the rate control how many frames a second to plan for.
    public func setExpectedFrameRate(_ value: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard value != expectedFrameRate else { return }
        expectedFrameRate = value
        if let session {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: value))
        }
    }

    /// Caps the picture's longest side; a new size starts a new session, so
    /// the next frame is a keyframe with its own description.
    public func setMaxDimension(_ value: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard value != maxDimension else { return }
        maxDimension = value
        sourceWidth = 0
        sourceHeight = 0
    }

    deinit { stop() }

    /// Computes the encoded frame size for a source, clamping the longest side to `maxDimension`
    /// while preserving aspect ratio and keeping both dimensions even (required for 4:2:0 H.264).
    /// A `maxDimension` of `0` (or a source already within the cap) only forces even dimensions.
    public static func encodeSize(sourceWidth: Int, sourceHeight: Int, maxDimension: Int) -> (width: Int, height: Int) {
        let w = max(2, sourceWidth)
        let h = max(2, sourceHeight)
        let longest = max(w, h)
        guard maxDimension > 0, longest > maxDimension else {
            return (forceEven(w), forceEven(h))
        }
        let scale = Double(maxDimension) / Double(longest)
        return (
            forceEven(Int((Double(w) * scale).rounded())),
            forceEven(Int((Double(h) * scale).rounded()))
        )
    }

    private static func forceEven(_ value: Int) -> Int {
        let v = max(2, value)
        return v - (v % 2)
    }

    /// `presentationTime`, when given, is the frame's time for the rate
    /// control; frames otherwise follow each other at `fps`.
    public func encode(_ source: CVPixelBuffer, forceKeyframe: Bool = false, presentationTime: CMTime? = nil, completion: (() -> Void)? = nil) {
        lock.lock()
        let sw = Int(CVPixelBufferGetWidth(source))
        let sh = Int(CVPixelBufferGetHeight(source))
        let rebuildRequested = failureLock.withLock {
            let requested = needsRebuild
            needsRebuild = false
            return requested
        }
        if session == nil || rebuildRequested || sw != sourceWidth || sh != sourceHeight {
            sourceWidth = sw
            sourceHeight = sh
            let target = Self.encodeSize(sourceWidth: sw, sourceHeight: sh, maxDimension: maxDimension)
            width = Int32(target.width)
            height = Int32(target.height)
            rebuildSession()
        }
        guard let session, let kind, let scaled = scaleBuffer(source) else {
            lock.unlock()
            completion?()
            return
        }

        frameCount += 1
        let pts = presentationTime ?? CMTime(value: frameCount, timescale: fps)
        let props: NSDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as NSDictionary
            : nil
        lock.unlock()

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: scaled,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            defer { completion?() }
            guard let self else {
                return
            }
            guard status == noErr else {
                self.noteFailedFrame(status, kind: kind)
                return
            }
            self.noteEncodedFrame()
            guard let sampleBuffer else {
                return
            }
            if let encoded = self.extract(from: sampleBuffer) { self.onEncoded?(encoded) }
        }
        if status != noErr {
            noteFailedFrame(status, kind: kind)
            completion?()
            return
        }
        if kind.flushesEachFrame {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        }
    }

    private func noteEncodedFrame() {
        failureLock.withLock { failedFrames = 0 }
    }

    private func noteFailedFrame(_ status: OSStatus, kind: EncoderKind) {
        let (failed, giveUp) = failureLock.withLock {
            failedFrames += 1
            let giveUp = !needsRebuild && failedFrames == Self.failuresBeforeFallback
            if giveUp, kind.next != nil {
                needsRebuild = true
            }
            return (failedFrames, giveUp)
        }
        if failed == 1 {
            DebugLog.error("stream", "the \(kind) H.264 encoder failed a frame (status \(status))")
        }
        guard giveUp else {
            return
        }
        guard let next = kind.next else {
            DebugLog.error("stream", "the \(kind) H.264 encoder failed \(failed) frames in a row (status \(status)): no encoder is left")
            return
        }
        Self.skip(kind)
        DebugLog.error("stream", "the \(kind) H.264 encoder failed \(failed) frames in a row (status \(status)): the \(next) encoder takes over")
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        if let session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
        if let transferSession {
            VTPixelTransferSessionInvalidate(transferSession)
            self.transferSession = nil
        }
        pool = nil
    }

    /// Scales (and copies) the live source IOSurface-backed buffer into a fresh pooled buffer of
    /// the encoded target size. The copy is required because the simulator reuses the source
    /// surface for the next frame; doing it through the GPU pixel-transfer session folds the
    /// downscale into the same step.
    private func scaleBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool, let transferSession else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let dst = out else { return nil }
        guard VTPixelTransferSessionTransferImage(transferSession, from: source, to: dst) == noErr else {
            return nil
        }
        return dst
    }

    private func rebuildSession() {
        if let session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }

        var next: VTCompressionSession?
        func create(spec: CFDictionary?) -> OSStatus {
            VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec,
                imageBufferAttributes: nil,
                compressedDataAllocator: kCFAllocatorDefault,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &next
            )
        }
        // A kind that cannot even create a session is skipped for this session only.
        var status: OSStatus = noErr
        var created: EncoderKind?
        var candidate: EncoderKind? = Self.firstKind
        while let current = candidate, created == nil {
            next = nil
            status = create(spec: current.specification)
            if status == noErr, next != nil {
                created = current
            }
            candidate = current.next
        }
        kind = created
        guard let created, let next else {
            DebugLog.error("stream", "no H.264 encoder (status \(status))")
            return
        }
        failureLock.withLock { failedFrames = 0 }
        DebugLog.info("stream", "H.264 encoder: \(created), \(width)x\(height)")

        let props: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: expectedFrameRate)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 5)),
        ]
        for (key, value) in props {
            VTSessionSetProperty(next, key: key, value: value as CFTypeRef)
        }
        if created.flushesEachFrame {
            VTSessionSetProperty(next, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        }
        VTCompressionSessionPrepareToEncodeFrames(next)
        session = next
        stateQueue.sync { emittedDescription = false }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(width),
            kCVPixelBufferHeightKey as String: Int(height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool)
        pool = newPool

        rebuildTransferSession()
    }

    private func rebuildTransferSession() {
        if let transferSession {
            VTPixelTransferSessionInvalidate(transferSession)
            self.transferSession = nil
        }
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) == noErr,
              let session else { return }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
        transferSession = session
    }

    private func extract(from sample: CMSampleBuffer) -> Encoded? {
        let isKeyframe = !notSync(sample)
        guard let dataBuf = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuf,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == noErr, let dataPointer else { return nil }
        let avcc = Data(bytes: dataPointer, count: totalLength)

        var description: Data?
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            let nextDescription = avcCBlob(from: format)
            let shouldEmit = stateQueue.sync { () -> Bool in
                if emittedDescription { return false }
                emittedDescription = nextDescription != nil
                return nextDescription != nil
            }
            if shouldEmit { description = nextDescription }
        }
        return Encoded(description: description, kind: isKeyframe ? .keyframe : .delta, avcc: avcc)
    }

    private func notSync(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let dict = CFArrayGetValueAtIndex(attachments, 0) else { return false }
        let cfDict = unsafeBitCast(dict, to: CFDictionary.self)
        return CFDictionaryContainsKey(cfDict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque())
    }

    private func avcCBlob(from format: CMFormatDescription) -> Data? {
        var spsCount = 0
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        var nalSize: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: 0,
            parameterSetPointerOut: &spsPtr,
            parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &spsCount,
            nalUnitHeaderLengthOut: &nalSize
        ) == noErr, let spsPtr, spsSize >= 4 else { return nil }

        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: 1,
            parameterSetPointerOut: &ppsPtr,
            parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil
        ) == noErr, let ppsPtr else { return nil }

        let sps = UnsafeBufferPointer(start: spsPtr, count: spsSize)
        let pps = UnsafeBufferPointer(start: ppsPtr, count: ppsSize)
        var blob = Data()
        blob.append(0x01)
        blob.append(sps[1]); blob.append(sps[2]); blob.append(sps[3])
        blob.append(0xFF)
        blob.append(0xE1)
        blob.append(UInt8((spsSize >> 8) & 0xFF)); blob.append(UInt8(spsSize & 0xFF))
        blob.append(contentsOf: sps)
        blob.append(0x01)
        blob.append(UInt8((ppsSize >> 8) & 0xFF)); blob.append(UInt8(ppsSize & 0xFF))
        blob.append(contentsOf: pps)
        return blob
    }
}

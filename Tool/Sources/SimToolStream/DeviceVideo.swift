import Accelerate
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import SimToolCore
import VideoToolbox

/// Decodes H.264 access units into BGRA pixel buffers the stream's encoder
/// takes, as a simulator's framebuffer gives them — cut to the picture the
/// stream shows: a device codes its screen in whole macroblocks (an iPhone
/// Air's 1260 × 2736 as 1264 × 2752) and says in the SPS what to crop.
public final class H264AccessUnitDecoder: @unchecked Sendable {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var decoded: CVPixelBuffer?
    /// The shown part of a decoded picture, top-left origin, in pixels.
    private var visible: CGRect?
    private let cropper = FrameCropper()

    public init() {}

    deinit { invalidate() }

    public func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    /// The picture `unit` carries. Nil until a keyframe with its parameter
    /// sets has come, or when the device sent a picture that does not decode.
    public func decode(_ unit: AccessUnitAssembler.AccessUnit) throws -> CVPixelBuffer? {
        if let newSPS = unit.sps, let newPPS = unit.pps, newSPS != sps || newPPS != pps {
            sps = newSPS
            pps = newPPS
            try makeSession()
        }
        guard let session, let format, !unit.units.isEmpty else { return nil }
        let avcc = AccessUnitAssembler.avcc(unit.units)
        var block: CMBlockBuffer?
        let length = avcc.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: 0, blockBufferOut: &block
        )
        guard status == noErr, let block else { throw StreamFormatError("CMBlockBuffer: \(status)") }
        status = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }
        guard status == noErr else { throw StreamFormatError("CMBlockBuffer copy: \(status)") }
        var sample: CMSampleBuffer?
        var sizes = [length]
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw StreamFormatError("CMSampleBuffer: \(status)") }
        decoded = nil
        var flags = VTDecodeInfoFlags()
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &flags) { [weak self] status, _, image, _, _ in
            guard status == noErr, let image else { return }
            self?.decoded = image
        }
        if status == kVTInvalidSessionErr {
            try makeSession()
            return nil
        }
        guard status == noErr, let decoded else { return nil }
        guard let visible, Int(visible.width) < CVPixelBufferGetWidth(decoded) || Int(visible.height) < CVPixelBufferGetHeight(decoded) else { return decoded }
        return cropper.crop(decoded, to: visible)
    }

    private func makeSession() throws {
        invalidate()
        guard let sps, let pps else { return }
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description else { throw StreamFormatError("The device's H.264 parameter sets do not read: \(status)") }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTDecompressionSession?
        let made = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created
        )
        guard made == noErr, let created else { throw StreamFormatError("No H.264 decoder for the device's stream: \(made)") }
        format = description
        session = created
        let aperture = CMVideoFormatDescriptionGetCleanAperture(description, originIsAtTopLeft: true).integral
        let coded = CMVideoFormatDescriptionGetDimensions(description)
        visible = aperture.width > 0 && aperture.height > 0 && (Int32(aperture.width) < coded.width || Int32(aperture.height) < coded.height) ? aperture : nil
    }
}

/// Copies a part of a picture into a buffer of its own, from a pool of that size.
final class FrameCropper: @unchecked Sendable {
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)

    /// `source`'s `rect` (top-left origin, pixels); `source` itself when the
    /// rect does not fit in it.
    func crop(_ source: CVPixelBuffer, to rect: CGRect) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { return source }
        let width = Int(rect.width), height = Int(rect.height)
        let left = max(0, Int(rect.minX)), top = max(0, Int(rect.minY))
        guard width > 0, height > 0, left + width <= CVPixelBufferGetWidth(source), top + height <= CVPixelBufferGetHeight(source) else { return source }
        if pool == nil || poolSize != (width, height) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            poolSize = (width, height)
        }
        var made: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made) }
        guard let destination = made ?? DeviceFrames.makeBuffer(width: width, height: height) else { return source }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(destination) else { return source }
        let fromRow = CVPixelBufferGetBytesPerRow(source), toRow = CVPixelBufferGetBytesPerRow(destination)
        for row in 0..<height {
            memcpy(to + row * toRow, from + (top + row) * fromRow + left * 4, width * 4)
        }
        return destination
    }
}

/// Turns and paints pictures into the BGRA buffers the encoder takes.
enum DeviceFrames {
    static func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        return buffer
    }

    /// `source` turned `degrees` clockwise (0, 90, 180, 270).
    static func rotated(_ source: CVPixelBuffer, clockwise degrees: Int) -> CVPixelBuffer? {
        let turn = ((degrees % 360) + 360) % 360
        guard turn != 0 else { return source }
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { return source }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let quarter = turn % 180 == 90
        guard let destination = makeBuffer(width: quarter ? height : width, height: quarter ? width : height) else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        var input = vImage_Buffer(data: CVPixelBufferGetBaseAddress(source), height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(source))
        var output = vImage_Buffer(data: CVPixelBufferGetBaseAddress(destination), height: vImagePixelCount(CVPixelBufferGetHeight(destination)), width: vImagePixelCount(CVPixelBufferGetWidth(destination)), rowBytes: CVPixelBufferGetBytesPerRow(destination))
        let constant: UInt8 = switch turn {
        case 90: UInt8(kRotate90DegreesClockwise)
        case 180: UInt8(kRotate180DegreesClockwise)
        default: UInt8(kRotate270DegreesClockwise)
        }
        var black: [UInt8] = [0, 0, 0, 255]
        let error = vImageRotate90_ARGB8888(&input, &output, constant, &black, vImage_Flags(kvImageNoFlags))
        return error == kvImageNoError ? destination : nil
    }

    /// A JPEG (or PNG) painted into a BGRA buffer.
    static func picture(_ data: Data) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let buffer = makeBuffer(width: image.width, height: image.height) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
}

/// A physical device's picture, through `axe stream-video`: what
/// `FrameCapture` is for a simulator.
///
/// The device's own H.264 stream comes first: smooth, and decoded here into
/// the frames the viewers' encoder takes. Its pictures keep the panel's
/// orientation, so they are turned upright as the interface is
/// (`setRotation`). When the device will not give it — Xcode's Device Hub
/// shows the screen, which takes the device's one native stream, or three
/// starts in a row bring no picture — AXe's screenshot stream stands in:
/// fewer frames, already upright. A stream that stops starts again by itself. A simulator
/// driven as a device (`SIMTOOL_DRIVE_WITH_AXE`) has only the latter.
///
/// A still screen sends nothing: the last picture is offered again every
/// 200 ms, marked unchanged, as `FrameCapture` does — a viewer that joins
/// gets a keyframe of it.
///
/// Paused (`setPaused`), the device stops sending its screen — it no longer
/// captures and encodes it, which costs it a good part of a core — while the
/// viewers keep the last picture, offered again as on a still screen.
public final class DeviceVideoCapture: @unchecked Sendable {
    public enum Source: String, Sendable {
        /// The device's native H.264.
        case native
        /// AXe's screenshot stream: JPEGs, length-prefixed.
        case screenshots
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "simtool.device-video", qos: .userInteractive)
    private var onFrame: ((CVPixelBuffer, CMTime, Bool) -> Void)?
    private var onStatus: ((String) -> Void)?
    private var process: Process?
    private var generation = 0
    private var stopping = false
    private var paused = false
    /// The stream a pause ended, while the device lets it go: a new one waits for it.
    private var releasing: Process?
    private var rotation = 0
    /// The panel in pixels, as the device reports it: a native picture is
    /// coded in whole macroblocks without saying so — an iPhone Air's
    /// 1260 × 2736 comes as 1264 × 2752, the screen at its top-left corner.
    private var panel: (width: Int, height: Int)?
    private let cropper = FrameCropper()
    private var lastFrame: CVPixelBuffer?
    private var lastFrameAt = Date.distantPast
    private var idleTimer: DispatchSourceTimer?
    private var udid = ""
    private var source: Source = .native
    /// Stream starts in a row that ended before a picture came.
    private var failures = 0
    private var deliveredSinceLaunch = false
    private(set) public var capturedWidth = 0
    private(set) public var capturedHeight = 0

    private let locateAxe: @Sendable () async throws -> URL

    public init(locateAxe: @escaping @Sendable () async throws -> URL = { try await AxeClient.url() }) {
        self.locateAxe = locateAxe
    }

    /// The picture's source now.
    public var currentSource: Source { lock.withLock { source } }

    /// Whether the device's stream is paused: the viewers keep the last picture.
    public var isPaused: Bool { lock.withLock { paused } }

    /// Pauses the device's stream, or starts it again; answers whether that changed anything.
    @discardableResult
    public func setPaused(_ pause: Bool) -> Bool {
        let (changed, running) = lock.withLock { () -> (Bool, Process?) in
            guard !stopping, paused != pause else { return (false, nil) }
            paused = pause
            guard pause else { return (true, nil) }
            // The stream's reader and its restart belong to a generation that is over now.
            generation += 1
            failures = 0
            let running = process
            releasing = running
            process = nil
            return (true, running)
        }
        guard changed else { return false }
        if pause {
            if let running, running.isRunning {
                running.interrupt()
                DispatchQueue.global().asyncAfter(deadline: .now() + 25) { if running.isRunning { running.terminate() } }
            }
            say("the device's picture is paused: the device does not send its screen")
            return true
        }
        // AXe holds the device's one stream until the device has let it go (up to ~15 s on a phone):
        // a new one asked for before then fails.
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(25)
            while let previous = self.lock.withLock({ self.releasing }), previous.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.2)
            }
            let resume = self.lock.withLock { () -> Bool in
                self.releasing = nil
                return !self.stopping && !self.paused && self.process == nil
            }
            if resume {
                self.say("the device's picture is on again")
                self.launch()
            }
        }
        return true
    }

    /// Starts streaming `udid`. `onStatus` hears what changed — the source,
    /// a restart — in words for the server's log.
    public func start(
        deviceUDID: String,
        preferNative: Bool = true,
        onStatus: @escaping (String) -> Void = { _ in },
        onFrame: @escaping (CVPixelBuffer, CMTime, _ changed: Bool) -> Void
    ) {
        lock.withLock {
            self.udid = deviceUDID
            self.onFrame = onFrame
            self.onStatus = onStatus
            self.stopping = false
            self.paused = false
            self.source = preferNative ? .native : .screenshots
            self.failures = 0
        }
        launch()
        startIdleTimer()
    }

    public func stop() {
        let running = lock.withLock {
            stopping = true
            generation += 1
            defer {
                process = nil
                onFrame = nil
                lastFrame = nil
            }
            return process
        }
        idleTimer?.cancel()
        idleTimer = nil
        guard let running, running.isRunning else { return }
        running.interrupt()
        // AXe waits for the device to drop its stream; past a few seconds that is its business.
        DispatchQueue.global().asyncAfter(deadline: .now() + 25) { if running.isRunning { running.terminate() } }
    }

    /// Clockwise degrees that turn the device's native picture upright for
    /// the interface — its `currentOrientation` — read as the device turns.
    public func setRotation(_ degrees: Int) {
        let turn = ((degrees % 360) + 360) % 360
        let changed = lock.withLock {
            defer { rotation = turn }
            return rotation != turn
        }
        if changed { refreshLastFrame() }
    }

    /// The panel's own size in pixels (`nativeSize`), which the native
    /// picture is cut to.
    public func setPanel(width: Int, height: Int) {
        lock.withLock { panel = width > 0 && height > 0 ? (width, height) : nil }
    }

    private func refreshLastFrame() {
        queue.async { [weak self] in
            guard let self else { return }
            let (frame, deliver) = self.lock.withLock { (self.lastFrame, self.onFrame) }
            guard let frame, let deliver else { return }
            deliver(frame, CMClockGetTime(CMClockGetHostTimeClock()), true)
        }
    }

    static func arguments(udid: String, source: Source) -> [String] {
        switch source {
        case .native: ["stream-video", "--udid", udid, "--format", "h264"]
        case .screenshots: ["stream-video", "--udid", udid, "--format", "raw", "--fps", "30", "--quality", "80"]
        }
    }

    /// What AXe says at the start of a native stream about turning it, in
    /// clockwise degrees: `Rotate them 90° clockwise`; 0 when upright.
    static func rotation(fromStatus text: String) -> Int? {
        if text.contains("Frames are upright") { return 0 }
        guard let range = text.range(of: "Rotate them ") else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    private func launch() {
        let (udid, source, myGeneration) = lock.withLock {
            generation += 1
            deliveredSinceLaunch = false
            return (self.udid, self.source, generation)
        }
        Task { [weak self] in
            guard let self else { return }
            let executable: URL
            do {
                executable = try await self.locateAxe()
            } catch {
                self.say("the device's picture needs AXe: \(error.localizedDescription)")
                return
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = Self.arguments(udid: udid, source: source)
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            process.standardInput = FileHandle.nullDevice
            let said = SaidBox()
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                said.append(data)
                let text = String(decoding: data, as: UTF8.self)
                if source == .native, let turn = Self.rotation(fromStatus: text) {
                    self?.lock.withLock { self?.rotation = turn }
                }
                for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
                    DebugLog.write("device-video", String(line))
                }
            }
            process.terminationHandler = { [weak self] ended in
                guard let self else { return }
                let text = said.text
                self.ended(ended, generation: myGeneration, source: source, said: text)
            }
            let current = self.lock.withLock { () -> Bool in
                guard !self.stopping, !self.paused, self.generation == myGeneration else { return false }
                return true
            }
            guard current else { return }
            do {
                try process.run()
            } catch {
                self.say("could not start axe stream-video: \(error.localizedDescription)")
                return
            }
            // Paused while it started: it is not the stream any more.
            let kept = self.lock.withLock { () -> Bool in
                guard !self.stopping, !self.paused, self.generation == myGeneration else {
                    if self.paused { self.releasing = process }
                    return false
                }
                self.process = process
                return true
            }
            guard kept else {
                process.interrupt()
                return
            }
            self.say(source == .native ? "streaming the device's own H.264 through AXe" : "streaming the device's screenshots through AXe")
            let handle = output.fileHandleForReading
            Thread.detachNewThread { [weak self] in
                self?.read(handle, source: source, generation: myGeneration)
            }
        }
    }

    private func ended(_ process: Process, generation ended: Int, source: Source, said: String) {
        let (stopping, current) = lock.withLock { (self.stopping || self.paused, self.generation == ended) }
        guard !stopping, current else { return }
        let reason = AxeClient.message(fromStderr: said) ?? "exit \(process.terminationStatus)"
        // A stream that gave pictures and stopped starts again at once; one
        // that keeps failing — the device locked or out of reach — less often.
        let failures = lock.withLock { () -> Int in
            failures = deliveredSinceLaunch ? 0 : failures + 1
            return failures
        }
        var next = source
        // Device Hub took the device's one native stream, or the device never
        // gave one: the screenshot stream works alongside it.
        if source == .native, said.contains("deviceStreamReplaced") || said.contains("Device Hub") || failures >= 3 {
            next = .screenshots
        }
        let delay = min(30, 2 * max(1, failures))
        lock.withLock { self.source = next }
        say("axe stream-video stopped (\(reason)); \(next == source ? "starting it again" : "switching to AXe's screenshot stream") in \(delay) s")
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            guard let self, !self.lock.withLock({ self.stopping || self.paused }) else { return }
            self.launch()
        }
    }

    /// Reads the stream until it ends: NAL units into pictures, or JPEGs.
    private func read(_ handle: FileHandle, source: Source, generation reading: Int) {
        let descriptor = handle.fileDescriptor
        var annexB = AnnexBReader()
        var assembler = AccessUnitAssembler()
        var jpegs = LengthPrefixedFrameReader()
        let decoder = H264AccessUnitDecoder()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        func deliver(_ unit: AccessUnitAssembler.AccessUnit) {
            do {
                if let picture = try decoder.decode(unit) { offer(picture, upright: false) }
            } catch {
                say("a picture from the device does not decode: \(error.localizedDescription)")
            }
        }
        while lock.withLock({ !stopping && generation == reading }) {
            // A pipe quiet after a write ends a whole access unit: AXe writes one at a time.
            if source == .native {
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 20) == 0 {
                    if let tail = annexB.flush() {
                        if let finished = assembler.feed(tail) { deliver(finished) }
                    }
                    if let finished = assembler.flush() { deliver(finished) }
                    continue
                }
            }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            let data = Data(buffer[0..<count])
            switch source {
            case .native:
                for unit in annexB.feed(data) {
                    if let finished = assembler.feed(unit) { deliver(finished) }
                }
            case .screenshots:
                do {
                    for frame in try jpegs.feed(data) {
                        if let picture = DeviceFrames.picture(frame) { offer(picture, upright: true) }
                    }
                } catch {
                    say("AXe's screenshot stream is out of step: \(error.localizedDescription)")
                    return
                }
            }
        }
        decoder.invalidate()
    }

    private func offer(_ picture: CVPixelBuffer, upright: Bool) {
        let (turn, panel) = upright ? (0, nil) : lock.withLock { (rotation, self.panel) }
        var shown = picture
        if let panel {
            let width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture)
            if (panel.width < width && panel.height <= height) || (panel.width <= width && panel.height < height) {
                shown = cropper.crop(picture, to: CGRect(x: 0, y: 0, width: panel.width, height: panel.height)) ?? picture
            }
        }
        guard let frame = DeviceFrames.rotated(shown, clockwise: turn) else { return }
        let deliver = lock.withLock { () -> ((CVPixelBuffer, CMTime, Bool) -> Void)? in
            deliveredSinceLaunch = true
            lastFrame = frame
            lastFrameAt = Date()
            capturedWidth = CVPixelBufferGetWidth(frame)
            capturedHeight = CVPixelBufferGetHeight(frame)
            return onFrame
        }
        deliver?(frame, CMClockGetTime(CMClockGetHostTimeClock()), true)
    }

    private func startIdleTimer() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (frame, deliver, quiet) = self.lock.withLock { (self.lastFrame, self.onFrame, Date().timeIntervalSince(self.lastFrameAt) >= 0.2) }
            guard quiet, let frame, let deliver else { return }
            deliver(frame, CMClockGetTime(CMClockGetHostTimeClock()), false)
        }
        idleTimer = timer
        timer.resume()
    }

    private func say(_ line: String) {
        DebugLog.info("device-video", line)
        let status = lock.withLock { onStatus }
        status?(line)
    }
}

/// What AXe said on stderr, the first 8 KB, from the reading thread.
private final class SaidBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock { if data.count < 8192 { data.append(chunk) } }
    }

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

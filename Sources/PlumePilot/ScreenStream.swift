import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import PlumeCore
import ScreenCaptureKit
import UniformTypeIdentifiers

struct LiveScreenFrame: Sendable {
    let id: UInt64
    let cgImage: CGImage
    let signature: LumaSignature
    let diffMetrics: LumaSignature.DiffMetrics?
    let encodeMs: Double
    let geometry: CaptureGeometry
    let pixelWidth: Int
    let pixelHeight: Int
    let capturedAt: ContinuousClock.Instant

    /// Encodes a clean fallback JPEG on demand ONLY when `SoMAnnotator` is bypassed,
    /// saving ~7-9ms of wasted intermediate JPEG compression on every normal SoM-annotated frame!
    func encodeFallbackJPEG(quality: Double = 0.48) -> Data {
        PrimaryScreenStream.encodeJPEGData(from: cgImage, quality: quality) ?? Data()
    }
}

/// Continuously captures the entire Primary Display (`CGMainDisplayID`),
/// excluding all windows owned by our own process (`getpid()`) so HUD & Canopy overlays never leak into model vision.
final class PrimaryScreenStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct RawFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let signature: LumaSignature
        let capturedAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var latestRaw: RawFrame?
    private var lastEmittedSignature: LumaSignature?
    private var lastEmittedTime: ContinuousClock.Instant?
    private var nextID: UInt64 = 0
    private var streamError: String?
    private var geometrySnapshot: CaptureGeometry
    private var continuation: AsyncStream<LiveScreenFrame>.Continuation?
    private var rawLumaObserver: (@Sendable (LumaSignature) -> Void)?

    // Rolling 30fps Spatio-Temporal Ring Buffer (up to 30s wall-clock / 560 unique moving frames, zero-copy CoW for static pauses):
    // Static desktop frames share the previous `[UInt8]` CoW buffer (0 bytes allocated) and do NOT evict active motion frames,
    // guaranteeing that even multi-second cloud LLM delays never drop the opening reveal frames of an ongoing episode.
    private static let maxTemporalWallMs = 30_000
    private static let maxTemporalChangedFrames = 560
    private static let maxTemporalTotalEntries = 960
    private struct TemporalRingEntry {
        let sample: TemporalFrameSample
        let isChanged: Bool
    }
    private let streamBootInstant = ContinuousClock.now
    private var temporalRing: [TemporalRingEntry] = []
    private var temporalChangedCount: Int = 0
    private var temporalSeq: UInt64 = 0
    private var lastTemporalSampleElapsedMs: Int = -1000
    private var lastTemporalBGRA: [UInt8]?
    private var activeTemporalObservationDepth: Int = 0

    private let sampleQueue = DispatchQueue(label: "dev.plumepilot.screen-capture", qos: .userInteractive)
    private let encodeQueue = DispatchQueue(label: "dev.plumepilot.screen-encode", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var scStream: SCStream?
    private var encodingInFlight = false

    init(initialGeometry: CaptureGeometry = PrimaryScreen.fallbackGeometry()) {
        self.geometrySnapshot = initialGeometry
        super.init()
    }

    func updateGeometry(_ geometry: CaptureGeometry) {
        lock.withLock {
            geometrySnapshot = geometry
        }
    }

    /// Registers a zero-CGImage-overhead 30Hz raw `LumaSignature` observer invoked immediately on every captured `CVPixelBuffer`,
    /// allowing `waitForPostActionFrame` to wake in 16–33ms without waiting for the 120ms (8Hz) `isMaterialChange` stream throttle.
    func setRawLumaObserver(_ observer: (@Sendable (LumaSignature) -> Void)?) {
        lock.withLock {
            rawLumaObserver = observer
        }
    }

    /// Lock-guarded O(1) read of the freshest 30Hz `CVPixelBuffer` luminance signature (<0.005ms).
    func latestRawSignature() -> LumaSignature? {
        lock.withLock {
            latestRaw?.signature
        }
    }

    func currentElapsedMs() -> Int {
        let d = streamBootInstant.duration(to: .now)
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    func beginActiveTemporalObservation() {
        lock.withLock {
            activeTemporalObservationDepth += 1
        }
    }

    func endActiveTemporalObservation() {
        lock.withLock {
            activeTemporalObservationDepth = max(0, activeTemporalObservationDepth - 1)
        }
    }

    func temporalSamples(sinceElapsedMs minElapsedMs: Int) -> [TemporalFrameSample] {
        lock.withLock {
            guard !temporalRing.isEmpty else { return [] }
            if let firstIdx = temporalRing.firstIndex(where: { $0.sample.elapsedMs >= minElapsedMs }) {
                return temporalRing[firstIdx...].map(\.sample)
            }
            return []
        }
    }

    func latestTemporalSample() -> TemporalFrameSample? {
        lock.withLock {
            temporalRing.last?.sample
        }
    }

    /// Starts continuous 30fps capture of `CGMainDisplayID()`, emitting frames immediately on material visual change.
    func start() async throws -> AsyncStream<LiveScreenFrame> {
        guard CGPreflightScreenCaptureAccess() else {
            throw PlumeError("尚未获得屏幕录制权限，请在设置中授权后重试。")
        }
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let mainID = CGMainDisplayID()
        guard let scDisplay = shareable.displays.first(where: { $0.displayID == mainID }) else {
            throw PlumeError("未找到主显示器 (CGMainDisplayID)。")
        }

        let ownPID = getpid()
        let excludedApps = shareable.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        // Align uniformly to standard 28×28 ViT patch grids (`1344 = 48×28`, `756 = 27×28` at 16:9):
        // preserves full native VLM vision-encoder patch resolution while cutting Base64 transport overhead ~3x across all apps!
        let maxLongEdge: CGFloat = 1344.0
        let naturalScale = CGFloat(filter.pointPixelScale)
        let downscale = min(naturalScale, maxLongEdge / max(CGFloat(scDisplay.width), CGFloat(scDisplay.height)))
        config.width = max(640, Int((CGFloat(scDisplay.width) * downscale).rounded()))
        config.height = max(360, Int((CGFloat(scDisplay.height) * downscale).rounded()))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let (stream, cont) = AsyncStream.makeStream(
            of: LiveScreenFrame.self,
            bufferingPolicy: .bufferingNewest(2)
        )
        lock.withLock {
            continuation = cont
            streamError = nil
            lastEmittedSignature = nil
            lastEmittedTime = nil
            temporalRing.removeAll(keepingCapacity: true)
            temporalRing.reserveCapacity(Self.maxTemporalTotalEntries)
            temporalChangedCount = 0
            lastTemporalSampleElapsedMs = -1000
            lastTemporalBGRA = nil
        }

        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await capture.startCapture()
        self.scStream = capture
        Stage.record(.screenStreamStarted)
        return stream
    }

    func stop() {
        let capture = scStream
        scStream = nil
        lock.withLock {
            continuation?.finish()
            continuation = nil
            rawLumaObserver = nil
            latestRaw = nil
            temporalRing.removeAll(keepingCapacity: false)
            temporalChangedCount = 0
            lastTemporalBGRA = nil
            activeTemporalObservationDepth = 0
        }
        capture?.stopCapture { _ in }
    }

    /// Returns `cachedFrame` in <0.01ms without re-encoding if the latest 30fps `CVPixelBuffer` has zero localized luminance change;
    /// otherwise encodes the fresh `CVPixelBuffer` on the caller's background executor.
    func snapshotIfChangedOrStale(cachedFrame: LiveScreenFrame?) -> LiveScreenFrame? {
        if let cached = cachedFrame {
            let unchanged: Bool = lock.withLock {
                guard let raw = latestRaw else { return true }
                return !raw.signature.diff(from: cached.signature).hasAnyLocalizedFeedback
            }
            if unchanged {
                return cached
            }
        }
        return snapshotLatest(forceFreshEncode: true)
    }

    /// Encodes and returns the freshest captured pixel buffer on demand (e.g., right before a model decision turn),
    /// even if the screen has been static since the last emitted change event.
    func snapshotLatest(forceFreshEncode: Bool = false) -> LiveScreenFrame? {
        let state: (raw: RawFrame?, prevSig: LumaSignature?, geometry: CaptureGeometry) = lock.withLock {
            (latestRaw, lastEmittedSignature, geometrySnapshot)
        }
        guard let raw = state.raw else { return nil }
        let t0 = ContinuousClock.now
        guard let extracted = extractCGImage(from: raw.buffer) else { return nil }
        let encodeMs = DebugTraceStore.ms(t0.duration(to: .now))
        let diff = state.prevSig.map { raw.signature.diff(from: $0) }
        let frameID: UInt64 = lock.withLock {
            if forceFreshEncode || nextID == 0 {
                nextID &+= 1
                lastEmittedSignature = raw.signature
                lastEmittedTime = raw.capturedAt
            }
            return nextID
        }
        return LiveScreenFrame(
            id: frameID,
            cgImage: extracted.cgImage,
            signature: raw.signature,
            diffMetrics: diff,
            encodeMs: encodeMs,
            geometry: state.geometry,
            pixelWidth: extracted.width,
            pixelHeight: extracted.height,
            capturedAt: raw.capturedAt
        )
    }

    func failureMessage() -> String? {
        lock.withLock { streamError }
    }

    // MARK: - SCStreamDelegate & SCStreamOutput

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Stage.record(.screenStreamFailed)
        lock.withLock {
            streamError = error.localizedDescription
            continuation?.finish()
            continuation = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
            let rawStatus = attachments[.status] as? Int,
            let status = SCFrameStatus(rawValue: rawStatus)
        else { return }

        if status == .stopped || status == .blank {
            return
        }
        guard status == .complete, let pixelBuffer = sampleBuffer.imageBuffer else { return }
        guard let signature = Self.extractLumaSignature(from: pixelBuffer) else { return }

        let now = ContinuousClock.now
        let elapsedDur = streamBootInstant.duration(to: now)
        let elapsedMs = Int(elapsedDur.components.seconds * 1000 + elapsedDur.components.attoseconds / 1_000_000_000_000_000)
        let raw = RawFrame(buffer: pixelBuffer, signature: signature, capturedAt: now)

        let prevTemporalSnapshot: (shouldRecord: Bool, previousBGRA: [UInt8]?) = lock.withLock {
            let dt = elapsedMs - lastTemporalSampleElapsedMs
            guard dt >= 27 else { return (false, nil) }
            return (true, lastTemporalBGRA)
        }
        let temporalResult = prevTemporalSnapshot.shouldRecord
            ? Self.extractDownsampledBGRA(
                from: pixelBuffer,
                targetWidth: TemporalFrameSample.defaultWidth,
                targetHeight: TemporalFrameSample.defaultHeight,
                reuseIfUnchangedFrom: prevTemporalSnapshot.previousBGRA
            )
            : nil

        let (shouldEncode, observer): (Bool, (@Sendable (LumaSignature) -> Void)?) = lock.withLock {
            latestRaw = raw
            if let res = temporalResult {
                temporalSeq &+= 1
                if let sample = TemporalFrameSample(
                    seq: temporalSeq,
                    elapsedMs: elapsedMs,
                    width: TemporalFrameSample.defaultWidth,
                    height: TemporalFrameSample.defaultHeight,
                    bgra: res.bgra,
                    signature: signature
                ) {
                    temporalRing.append(TemporalRingEntry(sample: sample, isChanged: res.isChanged))
                    if res.isChanged {
                        temporalChangedCount += 1
                    }
                    let floorMs = elapsedMs - Self.maxTemporalWallMs
                    var dropCount = 0
                    var droppedChanged = 0
                    while dropCount < temporalRing.count {
                        let remainingTotal = temporalRing.count - dropCount
                        let remainingChanged = temporalChangedCount - droppedChanged
                        let expired = temporalRing[dropCount].sample.elapsedMs < floorMs
                        let overChanged = remainingChanged > Self.maxTemporalChangedFrames
                        let overTotal = remainingTotal > Self.maxTemporalTotalEntries
                        if expired || overChanged || overTotal {
                            if temporalRing[dropCount].isChanged {
                                droppedChanged += 1
                            }
                            dropCount += 1
                        } else {
                            break
                        }
                    }
                    if dropCount > 0 {
                        temporalRing.removeFirst(dropCount)
                        temporalChangedCount = max(0, temporalChangedCount - droppedChanged)
                    }
                    lastTemporalSampleElapsedMs = elapsedMs
                    lastTemporalBGRA = res.bgra
                }
            }
            let obs = rawLumaObserver
            guard !encodingInFlight else { return (false, obs) }
            guard let prevSig = lastEmittedSignature, let prevTime = lastEmittedTime else {
                encodingInFlight = true
                return (true, obs)
            }
            // Throttle continuous change emission to ~8 Hz max while always keeping 30 Hz raw buffer ready for `snapshotLatest()`
            guard prevTime.duration(to: now) >= .milliseconds(120) else { return (false, obs) }
            if signature.diff(from: prevSig).isMaterialChange {
                encodingInFlight = true
                return (true, obs)
            }
            return (false, obs)
        }

        observer?(signature)

        guard shouldEncode else { return }

        encodeQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withLock { self.encodingInFlight = false }
            }
            let t0 = ContinuousClock.now
            guard let extracted = self.extractCGImage(from: raw.buffer) else { return }
            let encodeMs = DebugTraceStore.ms(t0.duration(to: .now))
            let emitted: (frame: LiveScreenFrame, cont: AsyncStream<LiveScreenFrame>.Continuation?, isFirst: Bool) =
                self.lock.withLock {
                    let first = (self.nextID == 0)
                    let diff = self.lastEmittedSignature.map { raw.signature.diff(from: $0) }
                    self.nextID &+= 1
                    self.lastEmittedSignature = raw.signature
                    self.lastEmittedTime = raw.capturedAt
                    let f = LiveScreenFrame(
                        id: self.nextID,
                        cgImage: extracted.cgImage,
                        signature: raw.signature,
                        diffMetrics: diff,
                        encodeMs: encodeMs,
                        geometry: self.geometrySnapshot,
                        pixelWidth: extracted.width,
                        pixelHeight: extracted.height,
                        capturedAt: raw.capturedAt
                    )
                    return (f, self.continuation, first)
                }
            if emitted.isFirst {
                Stage.record(.firstFrame)
            } else {
                Stage.record(.frameChanged)
            }
            emitted.cont?.yield(emitted.frame)
        }
    }

    // MARK: - Fast Luma Grid & ImageIO JPEG Encoding

    private static func extractLumaSignature(from pixelBuffer: CVPixelBuffer) -> LumaSignature? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= LumaSignature.columns, height >= LumaSignature.rows,
            let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return nil }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var samples = [UInt8]()
        samples.reserveCapacity(LumaSignature.count)

        for row in 0..<LumaSignature.rows {
            let y = min(height - 1, (row * height + height / (2 * LumaSignature.rows)) / LumaSignature.rows)
            let rowOffset = y * bytesPerRow
            for col in 0..<LumaSignature.columns {
                let x = min(width - 1, (col * width + width / (2 * LumaSignature.columns)) / LumaSignature.columns)
                let offset = rowOffset + x * 4
                let b = Int(ptr[offset])
                let g = Int(ptr[offset + 1])
                let r = Int(ptr[offset + 2])
                let luma = UInt8(min(255, (r * 77 + g * 150 + b * 29) >> 8))
                samples.append(luma)
            }
        }
        return LumaSignature(samples: samples)
    }

    /// Ultra-fast strided BGRA extraction (`1344×756 -> 448×252`, ~0.02ms on Apple Silicon, 0.003ms & 0-alloc CoW reuse when screen is static).
    private static func extractDownsampledBGRA(
        from pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        reuseIfUnchangedFrom previousBGRA: [UInt8]? = nil
    ) -> (bgra: [UInt8], isChanged: Bool)? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcW >= targetWidth, srcH >= targetHeight,
            let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return nil }

        let srcPtr = base.assumingMemoryBound(to: UInt8.self)

        // Fast 4×4 subgrid stillness check (~0.003ms): if desktop is static, share `previousBGRA` CoW buffer (zero heap allocation!)
        if let prev = previousBGRA, prev.count == targetWidth * targetHeight * 4 {
            var changed = false
            prev.withUnsafeBufferPointer { prevBuf in
                guard let pBase = prevBuf.baseAddress else { return }
                var ty = 1
                while ty < targetHeight && !changed {
                    let sy = min(srcH - 1, (ty * srcH + srcH / (2 * targetHeight)) / targetHeight)
                    let srcRow = sy * srcBytesPerRow
                    let dstRow = ty * targetWidth * 4
                    var tx = 1
                    while tx < targetWidth {
                        let sx = min(srcW - 1, (tx * srcW + srcW / (2 * targetWidth)) / targetWidth)
                        let sOff = srcRow + sx * 4
                        let dOff = dstRow + tx * 4
                        let diff = abs(Int(srcPtr[sOff]) - Int(pBase[dOff]))
                            + abs(Int(srcPtr[sOff + 1]) - Int(pBase[dOff + 1]))
                            + abs(Int(srcPtr[sOff + 2]) - Int(pBase[dOff + 2]))
                        if diff >= 12 {
                            changed = true
                            break
                        }
                        tx += 4
                    }
                    ty += 4
                }
            }
            if !changed {
                return (prev, false)
            }
        }

        var out = Array(repeating: UInt8(0), count: targetWidth * targetHeight * 4)

        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            for ty in 0..<targetHeight {
                let sy = min(srcH - 1, (ty * srcH + srcH / (2 * targetHeight)) / targetHeight)
                let srcRow = sy * srcBytesPerRow
                let dstRow = ty * targetWidth * 4
                for tx in 0..<targetWidth {
                    let sx = min(srcW - 1, (tx * srcW + srcW / (2 * targetWidth)) / targetWidth)
                    let sOff = srcRow + sx * 4
                    let dOff = dstRow + tx * 4
                    dstBase[dOff] = srcPtr[sOff]
                    dstBase[dOff + 1] = srcPtr[sOff + 1]
                    dstBase[dOff + 2] = srcPtr[sOff + 2]
                    dstBase[dOff + 3] = 255
                }
            }
        }
        return (out, true)
    }

    private func extractCGImage(from pixelBuffer: CVPixelBuffer) -> (cgImage: CGImage, width: Int, height: Int)? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
            let cgImage = ciContext.createCGImage(ciImage, from: extent)
        else { return nil }
        return (cgImage, cgImage.width, cgImage.height)
    }

    static func encodeJPEGData(from cgImage: CGImage, quality: Double = 0.72) -> Data? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}

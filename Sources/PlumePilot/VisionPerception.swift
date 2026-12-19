import CoreGraphics
import Foundation
import PlumeCore
import Vision

/// Universal Hybrid Visual Perception Layer:
/// Augments Accessibility (`AXUIElement`) trees with on-device Apple Neural Engine visual text/control layout detection
/// whenever the frontmost window exposes sparse or missing AX internals (e.g., Qt, DirectUI, Skia, Flutter, `<canvas>`, WebGL, games, remote desktops).
/// Zero app-specific rules: triggered strictly by spatial AX coverage density inside the active window.
public enum VisionPerception {
    public typealias ScreenRect = PlumeCore.NormalizedRect
    public typealias ScreenPoint = PlumeCore.NormalizedPoint

    public struct DetectedItem: Sendable {
        public let label: String
        public let box: ScreenRect
        public let confidence: Float
    }

    private static let chromeButtonLabels: Set<String> = [
        "关闭窗口", "最小化窗口", "缩放或全屏窗口",
    ]

    /// Pre-warms the Apple Neural Engine Vision text recognition graph in the background at session startup
    /// so live perception runs in ~45-75ms instead of paying a one-time cold compilation cost.
    public static func warmUp() {
        let width = 128
        let height = 64
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let img = ctx.makeImage() else {
            return
        }
        let req = makeRequest()
        try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
    }

    /// Universal spatial-density trigger:
    /// - Returns `false` (0ms overhead) for AX-rich native/web/IDE windows.
    /// - Returns `true` when the active window interior has `< 10` interactive AX controls (non-AX / custom UI apps),
    ///   OR when the main viewport body below a browser/app toolbar (`lower 75%` of a sizable window) has `< 4` AX controls (`<canvas>` / WebGL viewports).
    public static func shouldAugment(context: UIContextSnapshot?) -> Bool {
        guard let context else { return true }
        let elements = context.elements

        if let wb = context.windowBox, wb.width >= 80, wb.height >= 80 {
            let titlebarCutoff = wb.y + min(42, wb.height / 5)
            let interiorCount = elements.filter { el in
                guard !chromeButtonLabels.contains(el.label) else { return false }
                let c = el.box.center
                return c.x >= wb.x && c.x <= (wb.x + wb.width)
                    && c.y >= titlebarCutoff && c.y <= (wb.y + wb.height)
            }.count
            if interiorCount < 10 {
                return true
            }

            if wb.width >= 260 && wb.height >= 260 {
                let bodyTop = wb.y + min(125, wb.height / 4)
                let bodyCount = elements.filter { el in
                    let c = el.box.center
                    return c.x >= wb.x && c.x <= (wb.x + wb.width)
                        && c.y >= bodyTop && c.y <= (wb.y + wb.height)
                }.count
                if bodyCount < 4 {
                    return true
                }
            }
            return false
        }

        let nonChromeCount = elements.filter { !chromeButtonLabels.contains($0.label) }.count
        return nonChromeCount < 10
    }

    /// Runs hardware-ROI Apple Vision OCR on `cgImage` (can execute concurrently while `AXInspector` queries IPC).
    public static func detect(
        cgImage: CGImage,
        hintWindowBox: ScreenRect? = nil,
        excludedHUDRect: ScreenRect? = nil
    ) -> (items: [DetectedItem], durationMs: Double) {
        let t0 = ContinuousClock.now
        let imgW = cgImage.width
        let imgH = cgImage.height
        guard imgW >= 32, imgH >= 32 else {
            return ([], milliseconds(from: t0))
        }

        let roiTopLeft: ScreenRect
        if let wb = hintWindowBox, wb.width >= 60, wb.height >= 60 {
            roiTopLeft = wb
        } else {
            roiTopLeft = ScreenRect(x: 0, y: 34, width: 1000, height: 936)
        }

        let roiMinX = min(0.96, max(0.0, Double(roiTopLeft.x) / 1000.0))
        let roiMaxYTop = min(1.0, max(0.04, Double(roiTopLeft.y + roiTopLeft.height) / 1000.0))
        let roiMinYBottom = min(0.96, max(0.0, 1.0 - roiMaxYTop))
        let roiWidth = min(1.0 - roiMinX, max(0.04, Double(roiTopLeft.width) / 1000.0))
        let roiHeight = min(1.0 - roiMinYBottom, max(0.04, Double(roiTopLeft.height) / 1000.0))
        let visionROI = CGRect(x: roiMinX, y: roiMinYBottom, width: roiWidth, height: roiHeight)

        let request = makeRequest()
        request.regionOfInterest = visionROI
        do {
            try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        } catch {
            return ([], milliseconds(from: t0))
        }

        let observations = request.results ?? []
        guard !observations.isEmpty else {
            return ([], milliseconds(from: t0))
        }

        var rawItems: [DetectedItem] = []
        rawItems.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.18 else { continue }
            let cleaned = UIElementSnapshot.sanitizeText(top.string, maxLength: 90)
            guard isMeaningfulUILabel(cleaned) else { continue }

            // Vision boundingBox is normalized [0..1] inside `visionROI` with BOTTOM-LEFT origin
            let bb = obs.boundingBox
            let fullX = visionROI.minX + bb.minX * visionROI.width
            let fullYBottom = visionROI.minY + bb.minY * visionROI.height
            let fullW = bb.width * visionROI.width
            let fullH = bb.height * visionROI.height
            let fullYTop = 1.0 - (fullYBottom + fullH)

            let normX = Int((fullX * 1000.0).rounded())
            let normY = Int((fullYTop * 1000.0).rounded())
            let normW = max(8, Int((fullW * 1000.0).rounded()))
            let normH = max(8, Int((fullH * 1000.0).rounded()))

            guard normW <= 860, normH <= 220 else { continue }
            let rect = ScreenRect(x: normX, y: normY, width: normW, height: normH)

            if let hud = excludedHUDRect, intersects(rect, expand(hud, by: 4)) {
                continue
            }
            rawItems.append(DetectedItem(label: cleaned, box: rect, confidence: top.confidence))
        }

        return (rawItems, milliseconds(from: t0))
    }

    /// Merges pre-detected Vision items into `UIContextSnapshot`, scoping to `context.windowBox` and deduplicating against AX controls (< 0.3ms).
    public static func merge(
        detected rawItems: [DetectedItem],
        into context: UIContextSnapshot?,
        observationID: UInt64,
        maxAddedElements: Int = 72
    ) -> (snapshot: UIContextSnapshot, addedCount: Int) {
        let baseContext = context ?? UIContextSnapshot(
            observationID: observationID,
            frontmostApp: "主屏应用",
            pid: 0,
            elements: []
        )
        guard !rawItems.isEmpty else {
            return (baseContext, 0)
        }

        let existing = baseContext.elements
        let winBounds = baseContext.windowBox
        var accepted: [DetectedItem] = []

        for candidate in rawItems {
            if let wb = winBounds, wb.width >= 60, wb.height >= 60, !containsPoint(wb, candidate.box.center) {
                continue
            }
            let overlapsAX = existing.contains { axEl in
                guard axEl.role != "group" else { return false }
                return containsPoint(expand(axEl.box, by: 4), candidate.box.center)
                    || iou(axEl.box, candidate.box) >= 0.30
            }
            if overlapsAX { continue }

            if let dupIdx = accepted.firstIndex(where: { iou($0.box, candidate.box) >= 0.52 }) {
                if candidate.confidence > accepted[dupIdx].confidence {
                    accepted[dupIdx] = candidate
                }
                continue
            }
            accepted.append(candidate)
        }

        guard !accepted.isEmpty else {
            return (baseContext, 0)
        }

        accepted.sort { a, b in
            let bandA = a.box.center.y / 18
            let bandB = b.box.center.y / 18
            if bandA != bandB { return bandA < bandB }
            return a.box.x < b.box.x
        }

        let maxExistingRef = existing.compactMap { Int($0.ref) }.max() ?? existing.count
        var nextRef = maxExistingRef + 1
        var appended: [UIElementSnapshot] = []
        let limit = max(1, min(maxAddedElements, 130 - existing.count))

        for item in accepted.prefix(limit) {
            appended.append(
                UIElementSnapshot(
                    ref: "\(nextRef)",
                    role: "text",
                    label: item.label,
                    value: nil,
                    box: item.box,
                    enabled: true,
                    focused: false,
                    secure: false,
                    pressable: false,
                    editable: false
                )
            )
            nextRef += 1
        }

        let fused = UIContextSnapshot(
            observationID: baseContext.observationID,
            frontmostApp: baseContext.frontmostApp,
            bundleID: baseContext.bundleID,
            pid: baseContext.pid,
            windowTitle: baseContext.windowTitle,
            windowBox: baseContext.windowBox,
            focusedRef: baseContext.focusedRef,
            focusedSecure: baseContext.focusedSecure,
            runningApps: baseContext.runningApps,
            openWindows: baseContext.openWindows,
            elements: existing + appended
        )
        return (fused, appended.count)
    }

    /// Convenience single-call entry point combining `detect` + `merge`.
    public static func augment(
        context: UIContextSnapshot?,
        cgImage: CGImage,
        observationID: UInt64,
        excludedHUDRect: ScreenRect? = nil,
        maxAddedElements: Int = 72
    ) -> (snapshot: UIContextSnapshot, addedCount: Int, durationMs: Double) {
        let t0 = ContinuousClock.now
        let det = detect(
            cgImage: cgImage,
            hintWindowBox: context?.windowBox,
            excludedHUDRect: excludedHUDRect
        )
        let merged = merge(
            detected: det.items,
            into: context,
            observationID: observationID,
            maxAddedElements: maxAddedElements
        )
        return (merged.snapshot, merged.addedCount, milliseconds(from: t0))
    }

    // MARK: - Helpers

    private static func makeRequest() -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = false
        return req
    }

    private static func isMeaningfulUILabel(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                return true
            }
            // CJK Unified Ideographs & common UI symbols (×, +, ▶)
            if (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || scalar == "×" || scalar == "▶"
            {
                return true
            }
        }
        return false
    }

    private static func expand(_ r: ScreenRect, by pad: Int) -> ScreenRect {
        ScreenRect(
            x: max(0, r.x - pad),
            y: max(0, r.y - pad),
            width: r.width + pad * 2,
            height: r.height + pad * 2
        )
    }

    private static func containsPoint(_ r: ScreenRect, _ p: ScreenPoint) -> Bool {
        p.x >= r.x && p.x <= (r.x + r.width) && p.y >= r.y && p.y <= (r.y + r.height)
    }

    private static func intersects(_ a: ScreenRect, _ b: ScreenRect) -> Bool {
        let ix = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let iy = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        return ix > 0 && iy > 0
    }

    private static func iou(_ a: ScreenRect, _ b: ScreenRect) -> Double {
        let ix = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let iy = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        let inter = Double(ix * iy)
        guard inter > 0 else { return 0 }
        let union = Double(a.width * a.height + b.width * b.height) - inter
        return union > 0 ? inter / union : 0
    }

    private static func milliseconds(from start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }
}

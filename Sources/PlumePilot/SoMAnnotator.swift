import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PlumeCore
import UniformTypeIdentifiers

/// Thread-safe CoreGraphics + CoreText Set-of-Mark (`#ID`), Calibrated `0..1000` Edge Rulers,
/// and Proprioceptive Last-Pointer Crosshair (`⊕`) visual annotator.
public enum SoMAnnotator {
    /// Default cloud VLM upload long-edge resolution aligned to `28×28` ViT patches (`1064 = 38×28`; `16:9` -> `1064×588 = 38×21` patches).
    /// Local `ScreenCaptureKit` stays at `1344×756` for full-precision ANE `VisionPerception` OCR, while `#ID` badges and rulers
    /// are drawn at crisp native vector resolution AFTER downscaling onto `1064×588` (cutting ~33% ViT visual tokens and ~38% pixels!).
    public static let defaultUploadMaxLongEdge = 1064

    /// Single-owner pre-rasterized base canvas (`1064×588` screenshot + `0..1000` calibrated edge rulers)
    /// that can be rendered in parallel while `AXInspector` queries Accessibility IPC!
    public struct PreparedCanvas: @unchecked Sendable {
        fileprivate let context: CGContext
        public let width: Int
        public let height: Int
    }

    public static func prepareBaseCanvas(
        cgImage: CGImage,
        maxLongEdge: Int = defaultUploadMaxLongEdge
    ) -> PreparedCanvas? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let imgW: Int
        let imgH: Int
        let longEdge = max(srcW, srcH)
        if maxLongEdge > 0 && longEdge > maxLongEdge {
            let scale = Double(maxLongEdge) / Double(longEdge)
            let rawW = max(28, Int((Double(srcW) * scale).rounded()))
            let rawH = max(28, Int((Double(srcH) * scale).rounded()))
            // Snap to clean 28×28 ViT patch multiples when >= 560px so cloud vision encoders pay zero padding waste
            imgW = rawW >= 560 ? max(28, ((rawW + 14) / 28) * 28) : rawW
            imgH = rawH >= 336 ? max(28, ((rawH + 14) / 28) * 28) : rawH
        } else {
            imgW = srcW
            imgH = srcH
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: imgW,
            height: imgH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        let fW = CGFloat(imgW)
        let fH = CGFloat(imgH)
        ctx.interpolationQuality = (imgW == srcW && imgH == srcH) ? .none : .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: fW, height: fH))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 1. Calibrated 0..1000 Edge Rulers along Top and Left borders (visual coordinate grounding for unmarked icons/canvas)
        drawCalibratedEdgeRulers(in: ctx, width: fW, height: fH)
        return PreparedCanvas(context: ctx, width: imgW, height: imgH)
    }

    public static func finalizeOverlayAndEncode(
        canvas: PreparedCanvas,
        elements: [UIElementSnapshot],
        lastPointerPoint: NormalizedPoint? = nil,
        jpegQuality: Double = 0.48
    ) -> Data? {
        let ctx = canvas.context
        let fW = CGFloat(canvas.width)
        let fH = CGFloat(canvas.height)

        // 2. Set-of-Mark (#ID) bounding outlines & non-overlapping pill badges
        if !elements.isEmpty {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 11.5, nil)
            let whiteColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.98)
            let shadowBorderColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.45)

            var placedBadges: [CGRect] = []
            placedBadges.reserveCapacity(elements.count)

            var elementRects: [(el: UIElementSnapshot, cgRect: CGRect, color: (r: CGFloat, g: CGFloat, b: CGFloat))] = []
            elementRects.reserveCapacity(elements.count)

            for el in elements {
                let pxX = (CGFloat(el.box.x) / 1000.0) * fW
                let pxY = (CGFloat(el.box.y) / 1000.0) * fH
                let pxW = max(6.0, (CGFloat(el.box.width) / 1000.0) * fW)
                let pxH = max(6.0, (CGFloat(el.box.height) / 1000.0) * fH)
                // CoreGraphics bitmap context has (0, 0) at bottom-left
                let cgRect = CGRect(x: pxX, y: fH - pxY - pxH, width: pxW, height: pxH)
                let rgb = palette(for: el)
                elementRects.append((el, cgRect, rgb))

                let borderPath = CGPath(
                    roundedRect: cgRect.insetBy(dx: -0.5, dy: -0.5),
                    cornerWidth: 3.0,
                    cornerHeight: 3.0,
                    transform: nil
                )
                ctx.addPath(borderPath)
                ctx.setStrokeColor(CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: el.role == "text" ? 0.64 : 0.74))
                ctx.setLineWidth(el.role == "text" ? 1.25 : 1.5)
                ctx.strokePath()
            }

            for item in elementRects {
                let label = item.el.ref
                guard !label.isEmpty else { continue }

                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: whiteColor,
                ]
                guard let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary) else {
                    continue
                }
                let line = CTLineCreateWithAttributedString(attrStr)
                let textBounds = CTLineGetBoundsWithOptions(line, [])

                let badgeW = max(16.0, ceil(textBounds.width) + 8.0)
                let badgeH: CGFloat = 15.5
                let box = item.cgRect

                let candidates: [CGPoint] = [
                    CGPoint(x: box.minX - 2.0, y: box.maxY - badgeH + 5.0),
                    CGPoint(x: box.maxX - badgeW + 2.0, y: box.maxY - badgeH + 5.0),
                    CGPoint(x: box.minX - 2.0, y: box.minY - 3.0),
                    CGPoint(x: box.minX + min(box.width * 0.35, badgeW + 4.0), y: box.maxY - badgeH + 5.0),
                ]

                var chosenRect: CGRect?
                for pt in candidates {
                    let clamped = CGRect(
                        x: min(max(18.0, pt.x), max(18.0, fW - badgeW - 2.0)),
                        y: min(max(2.0, pt.y), max(2.0, fH - badgeH - 16.0)),
                        width: badgeW,
                        height: badgeH
                    )
                    let padded = clamped.insetBy(dx: -1.0, dy: -1.0)
                    if !placedBadges.contains(where: { $0.intersects(padded) }) {
                        chosenRect = clamped
                        break
                    }
                }

                let finalBadge = chosenRect ?? CGRect(
                    x: min(max(18.0, candidates[0].x), max(18.0, fW - badgeW - 2.0)),
                    y: min(max(2.0, candidates[0].y), max(2.0, fH - badgeH - 16.0)),
                    width: badgeW,
                    height: badgeH
                )
                placedBadges.append(finalBadge)

                let pillPath = CGPath(roundedRect: finalBadge, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
                ctx.addPath(pillPath)
                ctx.setFillColor(CGColor(red: item.color.r, green: item.color.g, blue: item.color.b, alpha: 0.94))
                ctx.fillPath()

                let outerStroke = CGPath(roundedRect: finalBadge.insetBy(dx: -0.5, dy: -0.5), cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                ctx.addPath(outerStroke)
                ctx.setStrokeColor(shadowBorderColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()

                ctx.addPath(pillPath)
                ctx.setStrokeColor(whiteColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()

                ctx.textMatrix = .identity
                let tx = finalBadge.minX + (badgeW - textBounds.width) * 0.5 - textBounds.minX
                let ty = finalBadge.minY + (badgeH - textBounds.height) * 0.5 - textBounds.minY
                ctx.textPosition = CGPoint(x: tx, y: ty)
                CTLineDraw(line, ctx)
            }
        }

        // 3. Proprioceptive Last-Pointer Reticle (`⊕`) so VLM visually sees where its previous click landed
        if let lastPt = lastPointerPoint {
            drawLastPointerReticle(in: ctx, point: lastPt, width: fW, height: fH)
        }

        return encodeJPEG(from: ctx, quality: jpegQuality)
    }

    public static func annotate(
        cgImage: CGImage,
        elements: [UIElementSnapshot],
        lastPointerPoint: NormalizedPoint? = nil,
        jpegQuality: Double = 0.48
    ) -> Data? {
        guard let canvas = prepareBaseCanvas(cgImage: cgImage) else { return nil }
        return finalizeOverlayAndEncode(
            canvas: canvas,
            elements: elements,
            lastPointerPoint: lastPointerPoint,
            jpegQuality: jpegQuality
        )
    }

    private static func drawCalibratedEdgeRulers(in ctx: CGContext, width fW: CGFloat, height fH: CGFloat) {
        guard fW >= 240, fH >= 160 else { return }
        let rulerFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 9.5, nil)
        let labelColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.95)
        let pillBg = CGColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 0.68)
        let tickStroke = CGColor(red: 1, green: 1, blue: 1, alpha: 0.85)
        let tickShadow = CGColor(red: 0, green: 0, blue: 0, alpha: 0.65)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: rulerFont,
            kCTForegroundColorAttributeName: labelColor,
        ]

        // Top horizontal ruler (x = 50..950)
        for step in stride(from: 50, through: 950, by: 50) {
            let x = (CGFloat(step) / 1000.0) * fW
            let isMajor = (step % 100 == 0)
            let tickLen: CGFloat = isMajor ? 7.0 : 4.0

            ctx.setStrokeColor(tickShadow)
            ctx.setLineWidth(2.2)
            ctx.move(to: CGPoint(x: x, y: fH))
            ctx.addLine(to: CGPoint(x: x, y: fH - tickLen))
            ctx.strokePath()

            ctx.setStrokeColor(tickStroke)
            ctx.setLineWidth(1.2)
            ctx.move(to: CGPoint(x: x, y: fH))
            ctx.addLine(to: CGPoint(x: x, y: fH - tickLen))
            ctx.strokePath()

            if isMajor, let attrStr = CFAttributedStringCreate(nil, "\(step)" as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attrStr)
                let bounds = CTLineGetBoundsWithOptions(line, [])
                let pw = ceil(bounds.width) + 5.0
                let ph: CGFloat = 11.5
                let pillRect = CGRect(x: x - pw * 0.5, y: fH - tickLen - ph - 1.0, width: pw, height: ph)
                let path = CGPath(roundedRect: pillRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
                ctx.addPath(path)
                ctx.setFillColor(pillBg)
                ctx.fillPath()
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(
                    x: pillRect.minX + (pw - bounds.width) * 0.5 - bounds.minX,
                    y: pillRect.minY + (ph - bounds.height) * 0.5 - bounds.minY
                )
                CTLineDraw(line, ctx)
            }
        }

        // Left vertical ruler (y = 50..950, top-down 0..1000)
        for step in stride(from: 50, through: 950, by: 50) {
            let y = fH - (CGFloat(step) / 1000.0) * fH
            let isMajor = (step % 100 == 0)
            let tickLen: CGFloat = isMajor ? 7.0 : 4.0

            ctx.setStrokeColor(tickShadow)
            ctx.setLineWidth(2.2)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: tickLen, y: y))
            ctx.strokePath()

            ctx.setStrokeColor(tickStroke)
            ctx.setLineWidth(1.2)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: tickLen, y: y))
            ctx.strokePath()

            if isMajor, let attrStr = CFAttributedStringCreate(nil, "\(step)" as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attrStr)
                let bounds = CTLineGetBoundsWithOptions(line, [])
                let pw = ceil(bounds.width) + 5.0
                let ph: CGFloat = 11.5
                let pillRect = CGRect(x: tickLen + 1.5, y: y - ph * 0.5, width: pw, height: ph)
                let path = CGPath(roundedRect: pillRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
                ctx.addPath(path)
                ctx.setFillColor(pillBg)
                ctx.fillPath()
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(
                    x: pillRect.minX + (pw - bounds.width) * 0.5 - bounds.minX,
                    y: pillRect.minY + (ph - bounds.height) * 0.5 - bounds.minY
                )
                CTLineDraw(line, ctx)
            }
        }
    }

    private static func drawLastPointerReticle(
        in ctx: CGContext,
        point: NormalizedPoint,
        width fW: CGFloat,
        height fH: CGFloat
    ) {
        let cx = (CGFloat(point.x) / 1000.0) * fW
        let cy = fH - (CGFloat(point.y) / 1000.0) * fH
        let radius: CGFloat = 10.5
        let arm: CGFloat = 15.5
        let magenta = CGColor(red: 1.0, green: 0.14, blue: 0.56, alpha: 0.96)
        let halo = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92)

        let ringRect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)

        // Outer white contrast halo
        ctx.setStrokeColor(halo)
        ctx.setLineWidth(3.4)
        ctx.strokeEllipse(in: ringRect)
        ctx.move(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.strokePath()

        // Inner vivid magenta crosshair
        ctx.setStrokeColor(magenta)
        ctx.setLineWidth(1.9)
        ctx.strokeEllipse(in: ringRect)
        ctx.move(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.strokePath()

        ctx.setFillColor(magenta)
        ctx.fillEllipse(in: CGRect(x: cx - 2.5, y: cy - 2.5, width: 5.0, height: 5.0))
    }

    private static func palette(for el: UIElementSnapshot) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if el.secure || el.editable {
            return (0.86, 0.40, 0.04) // Rich Amber for inputs
        }
        if el.role == "text" {
            return (0.14, 0.46, 0.74) // Crisp Slate-Cyan for Vision-perceived UI labels
        }
        if el.role == "link" {
            return (0.08, 0.42, 0.88) // Cobalt Blue for links
        }
        if el.role.contains("menu") || el.role == "tab" {
            return (0.54, 0.20, 0.82) // Vivid Purple for menus & tabs
        }
        return (0.04, 0.54, 0.42) // Deep Emerald Teal for buttons & controls
    }

    private static func encodeJPEG(from ctx: CGContext, quality: Double) -> Data? {
        guard let outImage = ctx.makeImage() else { return nil }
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
        CGImageDestinationAddImage(dest, outImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}

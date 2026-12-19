import AppKit
import PlumeCore
import QuartzCore

private final class CanopyPanel: NSPanel {
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

/// Full-screen, click-through hardware-accelerated overlay (`Canopy`) pinned strictly to the Primary Display.
/// Automatically excluded from `ScreenCaptureKit` because `PrimaryScreenStream` excludes our entire PID.
@MainActor
final class CanopyOverlay {
    enum BannerState {
        case hidden
        case activeListening
        case acting
        case awaitingConfirmation
    }

    private var window: NSPanel?
    private let rootLayer = CALayer()
    private let borderLayer = CAShapeLayer()
    private let annotationsLayer = CALayer()
    private let pointerLayer = CALayer()
    private let pointerDot = CAShapeLayer()
    private var annotationClearTask: Task<Void, Never>?

    private let tealColor = NSColor(calibratedRed: 0.16, green: 0.85, blue: 0.74, alpha: 1.0)
    private let amberColor = NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.20, alpha: 1.0)

    func attachToPrimaryScreen() {
        guard let screen = PrimaryScreen.nsScreen else { return }
        let frame = screen.frame
        if let existing = window {
            if existing.frame != frame {
                existing.setFrame(frame, display: true)
                layoutLayers(in: CGRect(origin: .zero, size: frame.size))
            }
            existing.orderFrontRegardless()
            return
        }

        let panel = CanopyPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let hostView = NSView(frame: CGRect(origin: .zero, size: frame.size))
        hostView.wantsLayer = true
        rootLayer.frame = hostView.bounds
        hostView.layer = rootLayer

        borderLayer.fillColor = nil
        borderLayer.lineWidth = 4.0
        borderLayer.opacity = 0.0
        rootLayer.addSublayer(borderLayer)

        annotationsLayer.frame = hostView.bounds
        rootLayer.addSublayer(annotationsLayer)

        setupPointerLayer()
        rootLayer.addSublayer(pointerLayer)

        layoutLayers(in: hostView.bounds)
        panel.contentView = hostView
        panel.orderFrontRegardless()
        self.window = panel
    }

    func hideAll() {
        annotationClearTask?.cancel()
        annotationClearTask = nil
        annotationsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        pointerLayer.opacity = 0.0
        borderLayer.opacity = 0.0
        window?.orderOut(nil)
    }

    func setBannerState(_ state: BannerState) {
        if state == .hidden {
            hideAll()
            return
        }
        attachToPrimaryScreen()
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.22)
        switch state {
        case .hidden:
            borderLayer.opacity = 0.0
        case .activeListening:
            borderLayer.strokeColor = tealColor.withAlphaComponent(0.32).cgColor
            borderLayer.lineWidth = 3.0
            borderLayer.opacity = 1.0
        case .acting:
            borderLayer.strokeColor = tealColor.withAlphaComponent(0.68).cgColor
            borderLayer.lineWidth = 4.0
            borderLayer.opacity = 1.0
        case .awaitingConfirmation:
            borderLayer.strokeColor = amberColor.withAlphaComponent(0.85).cgColor
            borderLayer.lineWidth = 5.0
            borderLayer.opacity = 1.0
        }
        CATransaction.commit()
    }

    func clearAnnotations() {
        annotationClearTask?.cancel()
        annotationClearTask = nil
        annotationsLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
    }

    /// Moves the visual AI co-pilot cursor indicator on the Primary Display and optionally emits a click ripple.
    func showPointer(at quartzPoint: CGPoint, geometry: CaptureGeometry, ripple: Bool = false) {
        attachToPrimaryScreen()
        guard let screen = PrimaryScreen.nsScreen else { return }
        let appKitGlobal = geometry.quartzToAppKit(quartzPoint)
        let localPoint = CGPoint(
            x: appKitGlobal.x - screen.frame.minX,
            y: appKitGlobal.y - screen.frame.minY
        )

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.10)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        pointerLayer.position = localPoint
        pointerLayer.opacity = 1.0
        CATransaction.commit()

        if ripple {
            emitClickRipple(at: localPoint)
        }
    }

    func hidePointer() {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.25)
        pointerLayer.opacity = 0.0
        CATransaction.commit()
    }

    /// Renders boxes, circles, directional arrows, and floating callout labels on the Primary Display
    /// using unified `0..1000 × 0..1000` normalized screen coordinates.
    func showAnnotations(
        _ items: [OverlayAnnotation],
        geometry: CaptureGeometry,
        amberHighlight: Bool = false,
        autoClearSeconds: Double? = 6.0
    ) {
        clearAnnotations()
        guard !items.isEmpty else { return }
        attachToPrimaryScreen()
        guard let screen = PrimaryScreen.nsScreen else { return }

        let stroke = (amberHighlight ? amberColor : tealColor).cgColor
        let fill = (amberHighlight ? amberColor : tealColor).withAlphaComponent(0.14).cgColor

        for item in items {
            let startGlobal = geometry.quartzToAppKit(geometry.toQuartz(NormalizedPoint(x: item.x, y: item.y)))
            let startLocal = CGPoint(
                x: startGlobal.x - screen.frame.minX,
                y: startGlobal.y - screen.frame.minY
            )

            switch item.kind {
            case .box:
                let normRect = NormalizedRect(
                    x: item.x,
                    y: item.y,
                    width: item.width ?? 72,
                    height: item.height ?? 50
                )
                let globalRect = geometry.quartzToAppKit(geometry.toQuartz(normRect))
                let localRect = globalRect.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
                    .insetBy(dx: -4, dy: -4)
                let shape = CAShapeLayer()
                shape.path = CGPath(roundedRect: localRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                shape.strokeColor = stroke
                shape.fillColor = fill
                shape.lineWidth = 3.0
                annotationsLayer.addSublayer(shape)
                if let text = item.text, !text.isEmpty {
                    addPillLabel(text, at: CGPoint(x: localRect.minX, y: localRect.maxY + 8), color: amberHighlight ? amberColor : tealColor)
                }

            case .circle:
                let normRadius = CGFloat(item.width ?? 44) * 0.5
                let radius = max(18.0, normRadius * (screen.frame.width / 1000.0))
                let circleRect = CGRect(
                    x: startLocal.x - radius,
                    y: startLocal.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                let shape = CAShapeLayer()
                shape.path = CGPath(ellipseIn: circleRect, transform: nil)
                shape.strokeColor = stroke
                shape.fillColor = fill
                shape.lineWidth = 3.0
                annotationsLayer.addSublayer(shape)
                if let text = item.text, !text.isEmpty {
                    addPillLabel(text, at: CGPoint(x: circleRect.midX - 40, y: circleRect.maxY + 8), color: amberHighlight ? amberColor : tealColor)
                }

            case .arrow:
                let endPt = NormalizedPoint(
                    x: item.toX ?? min(1000, item.x + 80),
                    y: item.toY ?? item.y
                )
                let endGlobal = geometry.quartzToAppKit(geometry.toQuartz(endPt))
                let endLocal = CGPoint(
                    x: endGlobal.x - screen.frame.minX,
                    y: endGlobal.y - screen.frame.minY
                )
                let arrowShape = makeArrowLayer(from: startLocal, to: endLocal, stroke: stroke)
                annotationsLayer.addSublayer(arrowShape)
                if let text = item.text, !text.isEmpty {
                    addPillLabel(text, at: CGPoint(x: startLocal.x, y: startLocal.y + 10), color: amberHighlight ? amberColor : tealColor)
                }

            case .label:
                if let text = item.text, !text.isEmpty {
                    addPillLabel(text, at: startLocal, color: amberHighlight ? amberColor : tealColor)
                }
            }
        }

        if let seconds = autoClearSeconds {
            annotationClearTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                if !Task.isCancelled {
                    self?.clearAnnotations()
                }
            }
        }
    }

    // MARK: - Layer Construction Helpers

    private func layoutLayers(in bounds: CGRect) {
        rootLayer.frame = bounds
        annotationsLayer.frame = bounds
        let inset = bounds.insetBy(dx: 3, dy: 3)
        borderLayer.frame = bounds
        borderLayer.path = CGPath(roundedRect: inset, cornerWidth: 16, cornerHeight: 16, transform: nil)
    }

    private func setupPointerLayer() {
        pointerLayer.bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
        pointerLayer.opacity = 0.0

        pointerDot.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 18, height: 18), transform: nil)
        pointerDot.fillColor = tealColor.withAlphaComponent(0.92).cgColor
        pointerDot.strokeColor = NSColor.white.cgColor
        pointerDot.lineWidth = 2.5
        pointerDot.shadowColor = NSColor.black.cgColor
        pointerDot.shadowOpacity = 0.45
        pointerDot.shadowRadius = 4
        pointerDot.shadowOffset = CGSize(width: 0, height: -1)
        pointerLayer.addSublayer(pointerDot)
    }

    private func emitClickRipple(at point: CGPoint) {
        let ring = CAShapeLayer()
        let size: CGFloat = 46
        ring.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        ring.position = point
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = nil
        ring.strokeColor = tealColor.cgColor
        ring.lineWidth = 3.0
        rootLayer.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.35
        scale.toValue = 1.45

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.38
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(410))
            ring.removeFromSuperlayer()
        }
    }

    private func makeArrowLayer(from start: CGPoint, to end: CGPoint, stroke: CGColor) -> CAShapeLayer {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)

        let angle = atan2(end.y - start.y, end.x - start.x)
        let headLength: CGFloat = 15.0
        let headAngle: CGFloat = .pi / 6.0
        let p1 = CGPoint(
            x: end.x - headLength * cos(angle - headAngle),
            y: end.y - headLength * sin(angle - headAngle)
        )
        let p2 = CGPoint(
            x: end.x - headLength * cos(angle + headAngle),
            y: end.y - headLength * sin(angle + headAngle)
        )
        path.move(to: end)
        path.addLine(to: p1)
        path.move(to: end)
        path.addLine(to: p2)

        let layer = CAShapeLayer()
        layer.path = path
        layer.strokeColor = stroke
        layer.fillColor = nil
        layer.lineWidth = 3.5
        layer.lineCap = .round
        layer.lineJoin = .round
        return layer
    }

    private func addPillLabel(_ text: String, at origin: CGPoint, color: NSColor) {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]
        let measured = (text as NSString).size(withAttributes: attrs)
        let pillW = min(380, ceil(measured.width) + 20)
        let pillH = ceil(measured.height) + 10

        let bg = CALayer()
        bg.frame = CGRect(x: max(12, origin.x), y: max(12, origin.y), width: pillW, height: pillH)
        bg.backgroundColor = color.withAlphaComponent(0.94).cgColor
        bg.cornerRadius = pillH / 2
        bg.shadowColor = NSColor.black.cgColor
        bg.shadowOpacity = 0.35
        bg.shadowRadius = 5

        let txt = CATextLayer()
        txt.string = NSAttributedString(string: text, attributes: attrs)
        txt.contentsScale = PrimaryScreen.nsScreen?.backingScaleFactor ?? 2.0
        txt.frame = CGRect(x: 10, y: 4, width: pillW - 20, height: pillH - 8)
        txt.truncationMode = .end
        bg.addSublayer(txt)

        annotationsLayer.addSublayer(bg)
    }
}

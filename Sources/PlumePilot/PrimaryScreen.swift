import AppKit
import CoreGraphics
import PlumeCore

/// Authoritative geometry helper for the Mac Primary Display (`CGMainDisplayID`).
enum PrimaryScreen {
    static var displayID: UInt32 {
        CGMainDisplayID()
    }

    static var quartzBounds: CGRect {
        CGDisplayBounds(CGMainDisplayID())
    }

    @MainActor
    static var nsScreen: NSScreen? {
        let id = CGMainDisplayID()
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == id
        }
    }

    @MainActor
    static func currentGeometry() -> CaptureGeometry? {
        let id = CGMainDisplayID()
        guard id != 0 else { return nil }
        let bounds = CGDisplayBounds(id)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        guard let screen = nsScreen else {
            return CaptureGeometry(displayID: id, quartzFrame: bounds, quartzWorkArea: bounds, primaryDisplayHeight: bounds.height)
        }
        let visible = screen.visibleFrame
        let quartzWork = CGRect(
            x: visible.minX,
            y: bounds.height - visible.maxY,
            width: visible.width,
            height: visible.height
        )
        return CaptureGeometry(
            displayID: id,
            quartzFrame: bounds,
            quartzWorkArea: quartzWork,
            primaryDisplayHeight: bounds.height,
            pixelScale: screen.backingScaleFactor
        )
    }

    nonisolated static func fallbackGeometry() -> CaptureGeometry {
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        return CaptureGeometry(
            displayID: id,
            quartzFrame: bounds,
            quartzWorkArea: bounds,
            primaryDisplayHeight: bounds.height,
            pixelScale: 2.0
        )
    }
}

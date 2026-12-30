import CoreGraphics
import Foundation

public enum PhoneOrientation: String, CaseIterable {
    case auto, portrait, landscape, system

    public func size(width: Int, height: Int) -> (Int, Int) {
        switch self {
        case .portrait: return (min(width,height), max(width,height))
        case .landscape: return (max(width,height), min(width,height))
        case .auto, .system: return (width,height)
        }
    }
}

/// CGDisplayBounds is the desktop coordinate system used by CGEvent. A system
/// rotation can change its axes without changing the underlying mode ID.
public struct DisplayLayout: Equatable {
    public let width: Int, height: Int, logicalW: Int, logicalH: Int, angle: Int
    public init(pixels: CGSize, desktop: CGSize, angle: Int) {
        let swap = (pixels.width > pixels.height) != (desktop.width > desktop.height)
        width = Int(swap ? pixels.height : pixels.width)
        height = Int(swap ? pixels.width : pixels.height)
        logicalW = Int(desktop.width)
        logicalH = Int(desktop.height)
        self.angle = angle
    }
}

extension VirtualDisplay {
    var layout: DisplayLayout? {
        guard displayID != CGMainDisplayID(), isIsolated, let mode = currentMode else { return nil }
        let desktop = CGDisplayBounds(displayID).size
        guard min(desktop.width, desktop.height) > 0, min(mode.pixels.width, mode.pixels.height) > 0 else { return nil }
        return DisplayLayout(pixels: mode.pixels, desktop: desktop, angle: Int(CGDisplayRotation(displayID)))
    }
}

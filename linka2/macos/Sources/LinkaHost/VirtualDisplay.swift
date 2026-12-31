import CoreGraphics
import CVirtualDisplay
import Foundation

/// Shared descriptor and mode parameters for every Linka virtual display.
/// Guided setup and normal Extend must use the same spec so macOS gives them
/// the same display identity and can reuse the saved arrangement.
public struct VirtualDisplaySpec: Equatable {
    public let name: String
    public let serial: UInt32
    public let sizeMillimeters: CGSize
    public let maxPixels: Int
    public let hiDPI: Bool
    public let refreshHz: Double

    public static func linka(host: UInt32, width: Int, height: Int) -> VirtualDisplaySpec {
        VirtualDisplaySpec(
            name: "Linka",
            serial: max(host, 1),
            sizeMillimeters: VirtualDisplay.physicalSize(width: width, height: height),
            maxPixels: 4096,
            hiDPI: VirtualDisplay.usesHiDPI(pixelWidth: width, pixelHeight: height),
            refreshHz: 30)
    }
}

/// An extra desktop created with CoreGraphics' CGVirtualDisplay (Mode 1).
/// Exists while this object lives; the OS removes it when we go away.
public final class VirtualDisplay {
    public let displayID: CGDirectDisplayID
    private let display: CGVirtualDisplay
    public let maxPixels: Int
    private var registered = false
    // Keep a stable identity across rotation and relaunch, but isolate
    // incompatible screen profiles from old WindowServer configurations.
    public static func profileSerial(host: UInt32, main: ModeSignature, width: Int, height: Int, alternate: Bool) -> UInt32 {
        var value = host
        for n in [main.width, main.height, main.pixelWidth, main.pixelHeight,
                  min(width, height), max(width, height)] {
            value = (value ^ UInt32(truncatingIfNeeded: n)) &* 16777619
        }
        return max(1, value & 0x7fffffff) | (alternate ? 0x80000000 : 0)
    }

    // Reconnect in the last verified orientation before following the sensor.
    public static func startupSize(width: Int, height: Int, lastLandscape: Bool?) -> (Int, Int) {
        guard let landscape = lastLandscape, landscape != (width > height) else { return (width, height) }
        return (height, width)
    }

    // Describe the phone's requested axis, independently of the temporary
    // startup mode WindowServer needs to recover its saved arrangement.
    public static func physicalSize(width: Int, height: Int) -> CGSize {
        CGSize(width: Double(width) * 25.4 / 160, height: Double(height) * 25.4 / 160)
    }

    public static func orientations(width: Int, height: Int) -> [CGSize] {
        let first = CGSize(width: width, height: height)
        return width == height ? [first] : [first, CGSize(width: height, height: width)]
    }

    public static func usesHiDPI(pixelWidth: Int, pixelHeight: Int) -> Bool {
        min(pixelWidth, pixelHeight) >= 1440
    }

    /// Desktop points registered for a pixel-sized desktop (mode points).
    public static func logicalSize(pixelWidth: Int, pixelHeight: Int) -> (width: Int, height: Int) {
        let scale = usesHiDPI(pixelWidth: pixelWidth, pixelHeight: pixelHeight) ? 2 : 1
        return (pixelWidth / scale, pixelHeight / scale)
    }

    // Before the first mode is registered the new object may have no topology.
    // Only its own settings can bootstrap it. Global transactions always need
    // a non-mirrored target, even on first activation.
    public static func canRegister(primary: Bool, online: Bool, mirrored: Bool, registered: Bool) -> Bool {
        !primary && (!mirrored || (!online && !registered))
    }

    public init?(name: String, serial: UInt32, sizeMillimeters: CGSize, maxPixels: Int) {
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "linka.virtual-display")
        desc.name = name
        desc.maxPixelsWide = UInt32(maxPixels)
        desc.maxPixelsHigh = UInt32(maxPixels)
        desc.sizeInMillimeters = sizeMillimeters
        desc.vendorID = 0x4C4B // "LK"
        desc.productID = 0x0002
        desc.serialNum = serial
        desc.redPrimary = CGPoint(x: 0.64, y: 0.33)
        desc.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        desc.bluePrimary = CGPoint(x: 0.15, y: 0.06)
        desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        desc.terminationHandler = { _, _ in Log.info("virtual display terminated by the system") }
        guard let d = CGVirtualDisplay(descriptor: desc), d.displayID != 0 else { return nil }
        display = d
        displayID = d.displayID
        self.maxPixels = maxPixels
    }

    public convenience init?(spec: VirtualDisplaySpec) {
        self.init(name: spec.name, serial: spec.serial, sizeMillimeters: spec.sizeMillimeters,
                  maxPixels: spec.maxPixels)
    }

    /// Register both axes once. Rotation selects a mode on this display only.
    public func apply(pixelWidth: Int, pixelHeight: Int, hidpi: Bool, refreshHz: Double) -> Bool {
        guard max(pixelWidth, pixelHeight) <= maxPixels else { return false }
        let scale = hidpi ? 2 : 1
        let pointsW = pixelWidth / scale, pointsH = pixelHeight / scale
        // A newly created display can report a transient mirror while registering.
        // Wait on this same object. Never configure a live mirror or the primary.
        if !registered {
            for _ in 0..<12 {
                guard displayID != CGMainDisplayID() else { return false }
                if CGDisplayIsOnline(displayID) == 0 || CGDisplayIsInMirrorSet(displayID) == 0 { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        let online = CGDisplayIsOnline(displayID) != 0
        let mirrored = CGDisplayIsInMirrorSet(displayID) != 0
        Log.event("Virtual mode request \(pixelWidth)x\(pixelHeight) vd=\(displayID) online=\(online) mirror=\(mirrored) registered=\(registered)")
        guard Self.canRegister(primary: displayID == CGMainDisplayID(), online: online,
                               mirrored: mirrored, registered: registered) else {
            Log.error("Virtual mode blocked by display topology")
            return false
        }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        func matches(_ mode: CGDisplayMode) -> Bool {
            mode.width == pointsW && mode.height == pointsH &&
            mode.pixelWidth == pixelWidth && mode.pixelHeight == pixelHeight
        }
        let available = registered ? CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] : nil
        if available?.contains(where: matches) != true {
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = hidpi ? 1 : 0
            settings.modes = Self.orientations(width: pointsW, height: pointsH).map {
                CGVirtualDisplayMode(width: UInt($0.width), height: UInt($0.height), refreshRate: refreshHz)
            }
            guard display.apply(settings) else { return false }
            registered = true
        }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] ?? []
            if let target = modes.first(where: matches) {
                guard displayID != CGMainDisplayID() else { return false }
                if CGDisplayIsInMirrorSet(displayID) != 0 {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                if let current = CGDisplayCopyDisplayMode(displayID), matches(current), layout != nil {
                    return true
                }
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return false }
                guard displayID != CGMainDisplayID(), CGDisplayIsInMirrorSet(displayID) == 0,
                      CGConfigureDisplayWithDisplayMode(config, displayID, target, nil) == .success else {
                    CGCancelDisplayConfiguration(config)
                    return false
                }
                guard CGCompleteDisplayConfiguration(config, .forSession) == .success else { return false }
                // WindowServer can report the previous mode for a few callbacks.
                for _ in 0..<30 {
                    if let m = currentMode, Int(m.pixels.width) == pixelWidth,
                       Int(m.pixels.height) == pixelHeight, layout != nil {
                        return true
                    }
                    Thread.sleep(forTimeInterval: 0.03)
                }
                return false
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    /// The virtual display exists with a usable mode and is not mirroring.
    public var isIsolated: Bool {
        currentMode != nil && CGDisplayIsActive(displayID) != 0 && CGDisplayIsInMirrorSet(displayID) == 0
    }

    public var currentMode: (points: CGSize, pixels: CGSize)? {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return (CGSize(width: mode.width, height: mode.height),
                CGSize(width: mode.pixelWidth, height: mode.pixelHeight))
    }

}

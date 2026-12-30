import CoreGraphics
import Foundation
import IOKit.graphics

/// WindowServer applies the default mode when it has no saved arrangement for a
/// new display set. Reject that transition *before* creating a CGVirtualDisplay.
public struct DisplaySafety: Equatable {
    public let id: CGDirectDisplayID
    public let mode: Int32
    public let defaultMode: Int32?
    public let bounds: CGRect
    public let pixels: CGSize
    public let refresh: Double
    public let mirrored: Bool
    public let online: Set<CGDirectDisplayID>

    public init(id: UInt32, mode: Int32, defaultMode: Int32?, bounds: CGRect,
                pixels: CGSize, refresh: Double, mirrored: Bool, online: Set<UInt32>) {
        self.id = id
        self.mode = mode
        self.defaultMode = defaultMode
        self.bounds = bounds
        self.pixels = pixels
        self.refresh = refresh
        self.mirrored = mirrored
        self.online = online
    }

    public var allowsCreation: Bool {
        id != 0 && online == [id] && !mirrored && mode == defaultMode && !bounds.isEmpty
    }

    public func accepts(_ now: DisplaySafety, virtual: CGDirectDisplayID) -> Bool {
        allowsCreation && virtual != 0 && virtual != id && now.online == [id, virtual]
            && now.id == id && !now.mirrored && now.mode == mode && now.bounds == bounds
            && now.pixels == pixels && now.refresh == refresh
    }

    public static func read() -> DisplaySafety? {
        let main = CGMainDisplayID()
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success,
              let mode = CGDisplayCopyDisplayMode(main),
              let modes = CGDisplayCopyAllDisplayModes(main, nil) as? [CGDisplayMode] else { return nil }
        let defaults = modes.filter { $0.ioFlags & UInt32(kDisplayModeDefaultFlag) != 0 }
        return DisplaySafety(id: main, mode: mode.ioDisplayModeID,
            defaultMode: defaults.count == 1 ? defaults[0].ioDisplayModeID : nil,
            bounds: CGDisplayBounds(main), pixels: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            refresh: mode.refreshRate, mirrored: CGDisplayIsInMirrorSet(main) != 0,
            online: Set(ids.prefix(Int(count))))
    }
}

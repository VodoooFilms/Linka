import Foundation

/// What the host can actually offer right now (pure input to the grant logic).
public struct HostEnvironment {
    public var virtualDisplayAvailable: Bool
    public var mainDisplayPoints: (w: Double, h: Double)

    public init(virtualDisplayAvailable: Bool, mainDisplayPoints: (w: Double, h: Double)) {
        self.virtualDisplayAvailable = virtualDisplayAvailable
        self.mainDisplayPoints = mainDisplayPoints
    }
}

public struct Grant {
    public var width: Int; public var height: Int
    public var fps: Int
    public var codec: UInt8
    public var bitrateKbps: UInt32
    public var flags: UInt8
    public var appMode: AppMode
    public var logicalW: Int; public var logicalH: Int
    public var hostCaps: UInt32
    /// True when capturing the main display (ControlView only).
    public var mirror: Bool
    /// Display to capture: virtual display id in Extend, main display otherwise. Set by caller.
    public var useVirtualDisplay: Bool
    public var notices: [Notice]
}

/// Pure mode-grant logic (PROTOCOL.md §6), shared by tests and the host session.
public enum ModeGrants {
    public static let controlViewMaxLongEdge = 640  // "360p" reference ceiling

    /// Regrant only when the long axis changes on our own extended desktop.
    public static func needsRotation(mode: AppMode, owned: Bool, current: (Int, Int), phone: (Int, Int)) -> Bool {
        guard mode == .extend, owned, min(phone.0, phone.1) >= 320,
              phone.0 != phone.1, current.0 != current.1 else { return false }
        return (current.0 > current.1) != (phone.0 > phone.1)
    }

    public static func monitorBitrate(width: Int, height: Int, fps: Int) -> UInt32 {
        UInt32(min(16_000, max(2_000, width * height * fps / 6000)))
    }

    public static func grant(req: ConfigReq, info: DeviceInfo?, env: HostEnvironment, streamId: UInt32) -> Grant {
        let devW = Int(info?.screenW ?? 1920)
        let devH = Int(info?.screenH ?? 1080)
        let maxRefresh = info.map { (1...1000).contains($0.maxRefresh) ? Int($0.maxRefresh) : 0 } ?? 0

        func clampFPS(_ requested: UInt16, default def: Int, cap: Int) -> Int {
            var fps = requested == 0 ? def : Int(requested)
            if maxRefresh >= 1 { fps = min(fps, maxRefresh) }
            return min(max(fps, 1), cap)
        }
        func evenClamp(_ v: Int, lo: Int, hi: Int) -> Int {
            min(max(v & ~1, lo), hi & ~1)
        }
        var notices: [Notice] = []
        switch req.appMode {
        case .controlView:
            let main = env.mainDisplayPoints
            let boxW = req.width == 0 ? 640 : Int(req.width)
            let boxH = req.height == 0 ? 640 : Int(req.height)
            let scale = min(Double(boxW) / main.w, Double(boxH) / main.h,
                            Double(controlViewMaxLongEdge) / max(main.w, main.h))
            let w = evenClamp(Int(main.w * scale), lo: 16, hi: controlViewMaxLongEdge)
            let h = evenClamp(Int(main.h * scale), lo: 16, hi: controlViewMaxLongEdge)
            let fps = clampFPS(req.refreshHz, default: 20, cap: 20)
            return Grant(
                width: w, height: h, fps: fps, codec: 1,
                bitrateKbps: req.bitrateKbps == 0 ? UInt32(min(2500, max(300, w * h * fps / 6000))) : min(req.bitrateKbps, 2500),
                flags: FrameFlag.mirror | FrameFlag.clientCursor,
                appMode: .controlView,
                logicalW: Int(main.w), logicalH: Int(main.h),
                hostCaps: HostCap.clipboard | HostCap.trackpadInput,
                mirror: true, useVirtualDisplay: false, notices: notices)

        case .extend:
            var w = req.width == 0 ? devW : Int(req.width)
            var h = req.height == 0 ? devH : Int(req.height)
            var limit = 3840
            if let info, info.maxDecodeW > 0 {
                limit = min(limit, Int(max(info.maxDecodeW, info.maxDecodeH)))
            }
            if w > limit || h > limit {
                let k = min(Double(limit) / Double(w), Double(limit) / Double(h))
                w = Int(Double(w) * k); h = Int(Double(h) * k)
                notices.append(Notice(code: 4, message: "resolution clamped to decoder limit"))
            }
            w = evenClamp(w, lo: 320, hi: 3840)
            h = evenClamp(h, lo: 240, hi: 3840)
            let fps = clampFPS(req.refreshHz, default: 30, cap: 30)
            let mirrorRequested = req.flags & FrameFlag.mirror != 0
            let useVirtual = !mirrorRequested && env.virtualDisplayAvailable
            let mirror = false
            if !useVirtual {
                notices.append(Notice(code: 3, message: "Extensión no disponible"))
            }
            var flags: UInt8 = 0
            let hidpi = req.flags & FrameFlag.hidpi != 0 && useVirtual
            if hidpi { flags |= FrameFlag.hidpi }
            var caps: UInt32 = HostCap.clipboard
            if useVirtual { caps |= HostCap.virtualDisplay }
            return Grant(
                width: w, height: h, fps: fps, codec: 1,
                bitrateKbps: req.bitrateKbps == 0 ? monitorBitrate(width: w, height: h, fps: fps) : req.bitrateKbps,
                flags: flags, appMode: .extend,
                logicalW: hidpi ? w / 2 : w, logicalH: hidpi ? h / 2 : h,
                hostCaps: caps,
                mirror: mirror, useVirtualDisplay: useVirtual, notices: notices)
        }
    }
}

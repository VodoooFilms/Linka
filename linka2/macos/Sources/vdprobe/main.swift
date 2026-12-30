import CoreGraphics
import Foundation
import LinkaHost

// vdprobe <create|apply|pin> [dpi]
// Creates a virtual display variant, holds it 12s so the caller can watch
// whether the physical main display mode changes. Exiting removes it.
let args = CommandLine.arguments.dropFirst()
let mode = args.first ?? "create"
let dpi = Double(args.dropFirst(1).first ?? "160") ?? 160
let initialMainModeID = CGDisplayCopyDisplayMode(CGMainDisplayID())?.ioDisplayModeID ?? -1

if mode == "listmodes" {
    let mainID = CGMainDisplayID()
    let cur = CGDisplayCopyDisplayMode(mainID)
    print("current: id=\(cur?.ioDisplayModeID ?? -1) w=\(cur?.width ?? -1) h=\(cur?.height ?? -1) px=\(cur?.pixelWidth ?? -1)x\(cur?.pixelHeight ?? -1)@\(cur?.refreshRate ?? -1)")
    let plain = CGDisplayCopyAllDisplayModes(mainID, nil) as? [CGDisplayMode] ?? []
    print("plain list (\(plain.count)):")
    for m in plain.suffix(14) {
        print("  id=\(m.ioDisplayModeID) pts=\(m.width)x\(m.height) px=\(m.pixelWidth)x\(m.pixelHeight)@\(m.refreshRate) flags=\(m.ioFlags)")
    }
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let dup = CGDisplayCopyAllDisplayModes(mainID, opts) as? [CGDisplayMode] ?? []
    print("dup-lowres list (\(dup.count)):")
    for m in dup.suffix(14) {
        print("  id=\(m.ioDisplayModeID) pts=\(m.width)x\(m.height) px=\(m.pixelWidth)x\(m.pixelHeight)@\(m.refreshRate) flags=\(m.ioFlags)")
    }
    exit(0)
}
let landscape = mode.contains("landscape")
let w = landscape ? 1600 : 720
let h = landscape ? 720 : 1600

let mm: CGSize = mode.contains("bigmm")
    ? CGDisplayScreenSize(CGMainDisplayID())
    : CGSize(width: Double(w) * 25.4 / dpi, height: Double(h) * 25.4 / dpi)
let hz: Double = mode.contains("60") ? 60 : 30
guard let vd = VirtualDisplay(name: "LinkaProbe", serial: 7, sizeMillimeters: mm, maxPixels: 4096) else {
    print("CREATE FAILED")
    exit(1)
}
print("created id=\(vd.displayID) mode=\(String(describing: vd.currentMode))")
fflush(stdout)

if mode.contains("apply") || mode.contains("pin") {
    let ok = vd.apply(pixelWidth: w, pixelHeight: h, hidpi: false, refreshHz: hz)
    print("apply=\(ok) mode=\(String(describing: vd.currentMode))")
    fflush(stdout)
}

if mode.contains("pin") || mode == "txn" {
    let mainID = CGMainDisplayID()
    let mainModes = CGDisplayCopyAllDisplayModes(mainID, nil) as? [CGDisplayMode] ?? []
    let mainMode = mainModes.first { $0.ioDisplayModeID == initialMainModeID }
        ?? CGDisplayCopyDisplayMode(mainID)
    // Wait until the virtual display is actually online with a usable mode list.
    for _ in 0..<20 {
        if vd.currentMode != nil, CGDisplayIsActive(vd.displayID) != 0 { break }
        Thread.sleep(forTimeInterval: 0.25)
    }
    // Wait until the virtual display is online with a real mode list.
    for _ in 0..<24 {
        if vd.currentMode != nil { break }
        Thread.sleep(forTimeInterval: 0.25)
    }
    let virtOpts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let virtModes = CGDisplayCopyAllDisplayModes(vd.displayID, virtOpts) as? [CGDisplayMode] ?? []
    print("virtual modes pre: \(virtModes.prefix(14).map { "\($0.pixelWidth)x\($0.pixelHeight)@\($0.refreshRate) id=\($0.ioDisplayModeID)" })")
    let virtMode = virtModes.first { $0.pixelWidth == w && $0.pixelHeight == h }
        ?? virtModes.max(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight })
        ?? CGDisplayCopyDisplayMode(vd.displayID)
    if let virtMode {
        print("chosen virt mode: \(virtMode.pixelWidth)x\(virtMode.pixelHeight) id=\(virtMode.ioDisplayModeID)")
    }
    fflush(stdout)
    if let mainMode, let virtMode {
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success {
            CGConfigureDisplayWithDisplayMode(config, mainID, mainMode, nil)
            CGConfigureDisplayOrigin(config, mainID, 0, 0)
            CGConfigureDisplayWithDisplayMode(config, vd.displayID, virtMode, nil)
            CGConfigureDisplayOrigin(config, vd.displayID, 1920, 0)
            let result = CGCompleteDisplayConfiguration(config, .forSession)
            print("pin transaction result=\(result.rawValue) mainModeID=\(mainMode.ioDisplayModeID)")
        }
    }
    fflush(stdout)
}

for tick in 1...(mode == "create" ? 12 : 3) {
    sleep(5)
    print("t+\(tick * 5)s mode=\(String(describing: vd.currentMode))")
    fflush(stdout)
}
print("probe exiting (display removed)")

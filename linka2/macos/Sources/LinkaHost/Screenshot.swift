import AppKit
import CoreGraphics
import Foundation
import LinkaProtocol
import ScreenCaptureKit

/// One-shot screenshots for Bridge's Capture action (old Linka 1.0 Bridge
/// parity). Uses ScreenCaptureKit on macOS 14+, so it needs the same Screen
/// Recording permission as the video pipeline.
public enum Screenshot {
    public struct Display {
        public let id: CGDirectDisplayID
        public let label: String
        public init(id: CGDirectDisplayID, label: String) {
            self.id = id
            self.label = label
        }
    }

    public enum ShotError: Error, CustomStringConvertible {
        case permission
        case displayNotFound
        case encodingFailed

        public var description: String {
            switch self {
            case .permission: return "Screen capture is not available. Allow Screen Recording for Linka 2 in System Settings."
            case .displayNotFound: return "No screen source was available."
            case .encodingFailed: return "Could not encode the screenshot."
            }
        }
    }

    /// Online physical displays in macOS order, labelled like the old Bridge
    /// ("Monitor 1", "Monitor 2", …). The optional Linka virtual display is
    /// excluded so Capture never screenshots the extended phone by mistake.
    public static func onlineDisplays(excluding excluded: CGDirectDisplayID?) -> [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        let result = CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count)
        guard result == .success else { return [] }
        var out: [Display] = []
        for id in ids.prefix(Int(count)) {
            if id == excluded { continue }
            out.append(Display(id: id, label: "Monitor \(out.count + 1)"))
            if out.count == 8 { break }
        }
        return out
    }

    /// Captures a display as PNG. Calls `completion` on an arbitrary queue.
    public static func capture(displayID: CGDirectDisplayID?, completion: @escaping (Result<Data, Error>) -> Void) {
        guard CGPreflightScreenCaptureAccess() else {
            completion(.failure(ShotError.permission))
            return
        }
        let target = displayID ?? CGMainDisplayID()
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == target }) else {
                    completion(.failure(ShotError.displayNotFound))
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                let w = CGDisplayPixelsWide(target)
                let h = CGDisplayPixelsHigh(target)
                config.width = max(1, w)
                config.height = max(1, h)
                config.showsCursor = false
                config.capturesAudio = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let rep = NSBitmapImageRep(cgImage: image)
                if let png = rep.representation(using: .png, properties: [:]) {
                    completion(.success(png))
                } else {
                    completion(.failure(ShotError.encodingFailed))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// PNG first; if a noisy screen pushes PNG past the Bridge limit, fall back
    /// to JPEG so Capture still works within 25 MB.
    public static func captureBridgeImage(displayID: CGDirectDisplayID?, completion: @escaping (Result<(data: Data, mime: String), Error>) -> Void) {
        capture(displayID: displayID) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let png):
                if png.count <= BridgeLimits.maxItemBytes {
                    completion(.success((png, "image/png")))
                    return
                }
                guard let rep = NSBitmapImageRep(data: png),
                      let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]),
                      jpeg.count <= BridgeLimits.maxItemBytes else {
                    completion(.failure(ShotError.encodingFailed))
                    return
                }
                completion(.success((jpeg, "image/jpeg")))
            }
        }
    }
}

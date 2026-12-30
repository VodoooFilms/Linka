import CoreGraphics
import Foundation

/// Resolution identity of a display mode: points, backing pixels and refresh.
public struct ModeSignature: Equatable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refresh: Double

    public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refresh: Double) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refresh = refresh
    }

    public init(_ mode: CGDisplayMode) {
        self.init(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                  pixelHeight: mode.pixelHeight, refresh: mode.refreshRate)
    }

    public static let fullHD = ModeSignature(width: 1920, height: 1080, pixelWidth: 1920,
                                             pixelHeight: 1080, refresh: 60)
    public static let sxgaFallback = ModeSignature(width: 1280, height: 1024, pixelWidth: 1280,
                                                   pixelHeight: 1024, refresh: 60)

    /// Same points, backing pixels and refresh (tolerance for 59.94/60 reporting).
    public func matches(_ other: ModeSignature) -> Bool {
        width == other.width && height == other.height
            && pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight
            && abs(refresh - other.refresh) < 0.1
    }

    public var label: String {
        "\(width)x\(height) px=\(pixelWidth)x\(pixelHeight)@\(String(format: "%.0f", refresh))"
    }
}

/// Read-only snapshot taken immediately before attaching a Linka desktop.
/// Never submits a mode, origin or persistence change for a physical display.
public struct MainDisplayGuard {
    public let id: CGDirectDisplayID
    public let signature: ModeSignature

    public init(id: CGDirectDisplayID, signature: ModeSignature) {
        self.id = id
        self.signature = signature
    }

    static func snapshot() -> Self? {
        let id = CGMainDisplayID()
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return Self(id: id, signature: ModeSignature(mode))
    }

    public func accepts(_ current: Self?) -> Bool {
        guard let current else { return false }
        return id == current.id && signature.matches(current.signature)
    }
}

import Foundation
import CoreGraphics

// Read the saved arrangement without editing WindowServer preferences.
// Reject ambiguous pairs and mirrored or overlapping layouts.
public struct SavedArrangement {
    public struct DisplayInfo: Equatable {
        public let uuid: String
        public let width: Double
        public let height: Double
        public let scale: Double
        public let hz: Double
        public let originX: Double
        public let originY: Double

        public init(uuid: String, width: Double, height: Double, scale: Double, hz: Double,
                    originX: Double, originY: Double) {
            self.uuid = uuid
            self.width = width
            self.height = height
            self.scale = scale
            self.hz = hz
            self.originX = originX
            self.originY = originY
        }
    }

    public struct Config: Equatable {
        public let displays: [DisplayInfo]
        /// False when any display entry was malformed; such a config never matches.
        public let valid: Bool
        public init(displays: [DisplayInfo], valid: Bool = true) {
            self.displays = displays
            self.valid = valid
        }
    }

    public enum SetupMatch: Equatable {
        case none, ambiguous, portrait, landscape
    }

    public static let plistPath = "/Library/Preferences/com.apple.windowserver.displays.plist"

    public static func uuidString(for displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }

    public static func parse(_ data: Data) -> [Config]? {
        guard let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let sets = dict["DisplayAnyUserSets"] as? [String: Any],
              let rawConfigs = sets["Configs"] as? [[String: Any]] else { return nil }
        return rawConfigs.map { raw in
            guard let entries = raw["DisplayConfig"] as? [[String: Any]] else {
                return Config(displays: [], valid: false)
            }
            var valid = true
            let displays = entries.compactMap { entry -> DisplayInfo? in
                guard let uuid = entry["UUID"] as? String, !uuid.isEmpty,
                      let info = entry["CurrentInfo"] as? [String: Any],
                      let w = number(info["Wide"]), let h = number(info["High"]),
                      let scale = number(info["Scale"]), let hz = number(info["Hz"]),
                      let x = number(info["OriginX"]), let y = number(info["OriginY"]) else {
                    valid = false
                    return nil
                }
                return DisplayInfo(uuid: uuid, width: w, height: h, scale: scale, hz: hz,
                                   originX: x, originY: y)
            }
            return Config(displays: displays, valid: valid)
        }
    }

    public static func loadConfigs(path: String = plistPath) -> [Config]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return parse(data)
    }

    public static func compatible(_ state: DisplaySafety, candidates: [Bool]) -> Bool? {
        guard state.id != 0, state.online == [state.id], !state.mirrored,
              !state.bounds.isEmpty, state.defaultMode != nil, candidates.count == 1 else { return nil }
        return candidates.first
    }

    private static func candidate(_ config: Config, mainUUID: String, otherUUID: String?,
                                  bounds: CGRect, refresh: Double,
                                  width: Double, height: Double) -> Bool? {
        guard config.valid, config.displays.count == 2,
              let main = config.displays.first(where: { $0.uuid == mainUUID }),
              let other = config.displays.first(where: { $0.uuid != mainUUID }) else { return nil }
        if let otherUUID, other.uuid != otherUUID { return nil }
        guard main.width == Double(bounds.width), main.height == Double(bounds.height),
              main.scale == 1, main.originX == 0, main.originY == 0,
              abs(main.hz - refresh) < 0.01, abs(other.hz - 30) < 0.01, other.scale == 1,
              other.width > 0, other.height > 0,
              [other.width, other.height].sorted() == [width, height].sorted(),
              !CGRect(x: other.originX, y: other.originY, width: other.width, height: other.height)
                  .intersects(bounds) else { return nil }
        return other.width > other.height
    }

    public static func orientation(state: DisplaySafety, mainUUID: String, configs: [Config],
                                   width: Int, height: Int) -> Bool? {
        guard state.id != 0, state.online == [state.id], !state.mirrored,
              !state.bounds.isEmpty, state.defaultMode != nil,
              state.pixels == state.bounds.size else { return nil }
        let points = VirtualDisplay.logicalSize(pixelWidth: width, pixelHeight: height)
        let matches = configs.compactMap { config in
            candidate(config, mainUUID: mainUUID, otherUUID: nil, bounds: state.bounds,
                      refresh: state.refresh, width: Double(points.width), height: Double(points.height))
        }
        return compatible(state, candidates: matches)
    }

    public static func orientation(_ state: DisplaySafety, width: Int, height: Int) -> Bool? {
        guard let uuid = uuidString(for: state.id), let configs = loadConfigs() else { return nil }
        return orientation(state: state, mainUUID: uuid, configs: configs, width: width, height: height)
    }

    /// Used while the temporary setup display is online: the main display must
    /// match the captured baseline and the saved pair must name that exact
    /// temporary display UUID, with no extra or overlapping displays.
    public static func setupMatch(configs: [Config], mainUUID: String, virtualUUID: String,
                                  baseline: ModeSignature, bounds: CGRect,
                                  phoneWidth: Int, phoneHeight: Int) -> SetupMatch {
        guard !mainUUID.isEmpty, !virtualUUID.isEmpty, mainUUID != virtualUUID,
              bounds.width > 0, bounds.height > 0,
              baseline.width == Int(bounds.width), baseline.height == Int(bounds.height),
              baseline.pixelWidth == baseline.width, baseline.pixelHeight == baseline.height,
              phoneWidth > 0, phoneHeight > 0 else { return .none }
        let points = VirtualDisplay.logicalSize(pixelWidth: phoneWidth, pixelHeight: phoneHeight)
        let matches = configs.compactMap { config in
            candidate(config, mainUUID: mainUUID, otherUUID: virtualUUID, bounds: bounds,
                      refresh: baseline.refresh, width: Double(points.width), height: Double(points.height))
        }
        switch matches.count {
        case 0: return .none
        case 1: return matches[0] ? .landscape : .portrait
        default: return .ambiguous
        }
    }
}

@_silgen_name("CGDisplayCreateUUIDFromDisplayID") private func CGDisplayCreateUUIDFromDisplayID(_ id: UInt32) -> Unmanaged<CFUUID>?

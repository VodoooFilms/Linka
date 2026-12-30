import Foundation
import CoreGraphics

// Read the saved arrangement without editing WindowServer preferences.
// Reject ambiguous pairs and mirrored or overlapping layouts.
public struct SavedArrangement {
    public static func compatible(_ state: DisplaySafety, candidates: [Bool]) -> Bool? {
        guard state.id != 0, state.online == [state.id], !state.mirrored,
              !state.bounds.isEmpty, state.defaultMode != nil, candidates.count == 1 else { return nil }
        return candidates.first
    }
    public static func orientation(_ state: DisplaySafety, width: Int, height: Int) -> Bool? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(state.id)?.takeRetainedValue(),
              let data = try? Data(contentsOf: URL(fileURLWithPath:"/Library/Preferences/com.apple.windowserver.displays.plist")),
              let dict = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
              let sets = dict["DisplayAnyUserSets"] as? [String:Any],
              let configs = sets["Configs"] as? [[String:Any]] else { return nil }
        let id = CFUUIDCreateString(nil,uuid) as String
        let matches = configs.compactMap { config -> Bool? in
            guard let pair = config["DisplayConfig"] as? [[String:Any]], pair.count == 2,
                  let main = pair.first(where: { $0["UUID"] as? String == id })?["CurrentInfo"] as? [String:Double],
                  let other = pair.first(where: { $0["UUID"] as? String != id })?["CurrentInfo"] as? [String:Double],
                  main["Wide"] == state.bounds.width, main["High"] == state.bounds.height,
                  main["Scale"] == 1, state.pixels == state.bounds.size,
                  main["Hz"] == state.refresh, other["Hz"] == 30, other["Scale"] == 1,
                  let w = other["Wide"], let h = other["High"],
                  let x = other["OriginX"], let y = other["OriginY"],
                  main["OriginX"] == 0, main["OriginY"] == 0,
                  !CGRect(x:x,y:y,width:w,height:h).intersects(state.bounds),
                  [w,h].sorted() == [Double(width),Double(height)].sorted() else {return nil}
            return w > h
        }
        return compatible(state,candidates:matches)
    }
}

@_silgen_name("CGDisplayCreateUUIDFromDisplayID") private func CGDisplayCreateUUIDFromDisplayID(_ id: UInt32) -> Unmanaged<CFUUID>?

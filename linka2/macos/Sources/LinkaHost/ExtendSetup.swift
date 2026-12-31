import CoreGraphics
import Foundation

/// Public state of the guided Extend setup. The host never changes the
/// physical display configuration; it only creates a temporary Linka display
/// after explicit consent and waits for the user to save the layout in macOS.
public struct ExtendSetupOffer: Equatable {
    public let mainWidth: Int
    public let mainHeight: Int
    public let mainRefreshHz: Int
    public let linkaWidth: Int
    public let linkaHeight: Int

    public init(mainWidth: Int, mainHeight: Int, mainRefreshHz: Int,
                linkaWidth: Int, linkaHeight: Int) {
        self.mainWidth = mainWidth
        self.mainHeight = mainHeight
        self.mainRefreshHz = mainRefreshHz
        self.linkaWidth = linkaWidth
        self.linkaHeight = linkaHeight
    }

    public var mainLabel: String { "\(mainWidth)×\(mainHeight)" }
}

public enum ExtendSetupState: Equatable {
    case idle
    case needed(ExtendSetupOffer)
    case preparing(ExtendSetupOffer)
    case waiting(ExtendSetupOffer)
    case finishing(ExtendSetupOffer)
    case failed(ExtendSetupOffer, String)
}

/// Captured just before the user consents to adding the temporary display.
public struct ExtendSetupPlan: Equatable {
    public let mainID: CGDirectDisplayID
    public let modeID: Int32
    public let baseline: ModeSignature
    public let bounds: CGRect
    public let pixels: CGSize
    public let width: Int
    public let height: Int
    public let spec: VirtualDisplaySpec

    public var offer: ExtendSetupOffer {
        ExtendSetupOffer(mainWidth: baseline.width, mainHeight: baseline.height,
                         mainRefreshHz: Int(baseline.refresh.rounded()),
                         linkaWidth: width, linkaHeight: height)
    }

    /// Offer setup only for a single, non-mirrored, 1× main display using a
    /// known non-default mode. Any other block keeps the existing safe refusal.
    public static func make(from state: DisplaySafety, host: UInt32,
                            width: Int, height: Int) -> ExtendSetupPlan? {
        guard state.id != 0, state.online == [state.id], !state.mirrored,
              state.bounds.origin == .zero,
              let defaultMode = state.defaultMode, state.mode != defaultMode,
              state.pixels == state.bounds.size, state.refresh > 0,
              width > 0, height > 0, max(width, height) <= 4096 else { return nil }
        let bw = state.bounds.width, bh = state.bounds.height
        guard bw > 0, bh > 0, bw == bw.rounded(.towardZero), bh == bh.rounded(.towardZero),
              let mainW = Int(exactly: bw), let mainH = Int(exactly: bh),
              let pixelW = Int(exactly: state.pixels.width), let pixelH = Int(exactly: state.pixels.height),
              pixelW == mainW, pixelH == mainH else { return nil }
        let baseline = ModeSignature(width: mainW, height: mainH, pixelWidth: pixelW,
                                     pixelHeight: pixelH, refresh: state.refresh)
        return ExtendSetupPlan(
            mainID: state.id, modeID: state.mode, baseline: baseline,
            bounds: state.bounds, pixels: state.pixels, width: width, height: height,
            spec: VirtualDisplaySpec.linka(host: host, width: width, height: height))
    }
}

public enum ExtendSetupEvaluation: Equatable {
    case waiting
    case ambiguous
    case ready(landscape: Bool)
}

public enum ExtendSetup {
    /// Pure readiness check for polling while the temporary display is online.
    /// The main display must be back on its exact baseline mode, the topology
    /// must be exactly main + temporary Linka (unmirrored), and macOS must
    /// have saved one unique matching two-display layout.
    public static func evaluate(state: DisplaySafety, configs: [SavedArrangement.Config],
                                mainUUID: String, virtualUUID: String,
                                virtualID: CGDirectDisplayID, virtualIsolated: Bool,
                                plan: ExtendSetupPlan) -> ExtendSetupEvaluation {
        guard virtualID != 0, virtualID != plan.mainID, virtualIsolated,
              state.id == plan.mainID, state.online == [plan.mainID, virtualID],
              !state.mirrored, state.mode == plan.modeID,
              state.bounds == plan.bounds, state.pixels == plan.pixels,
              abs(state.refresh - plan.baseline.refresh) < 0.1 else { return .waiting }
        switch SavedArrangement.setupMatch(
            configs: configs, mainUUID: mainUUID, virtualUUID: virtualUUID,
            baseline: plan.baseline, bounds: plan.bounds,
            phoneWidth: plan.width, phoneHeight: plan.height) {
        case .none: return .waiting
        case .ambiguous: return .ambiguous
        case .portrait: return .ready(landscape: false)
        case .landscape: return .ready(landscape: true)
        }
    }
}

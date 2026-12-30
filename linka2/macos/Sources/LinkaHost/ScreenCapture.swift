import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

public enum CaptureError: Error, CustomStringConvertible {
    case displayNotFound(CGDirectDisplayID)
    case start(String)
    public var description: String {
        switch self {
        case .displayNotFound(let id): return "display \(id) not available to ScreenCaptureKit"
        case .start(let msg): return "SCStream start: \(msg)"
        }
    }
}

/// Captures one display with ScreenCaptureKit as 4:2:0 bi-planar pixel buffers.
/// Only ever runs while a stream is granted — nothing polls in the background.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    public struct Settings {
        public var displayID: CGDirectDisplayID
        public var width: Int
        public var height: Int
        public var fps: Int
        public var showsCursor: Bool
        public init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, showsCursor: Bool = true) {
            self.displayID = displayID; self.width = width; self.height = height
            self.fps = fps; self.showsCursor = showsCursor
        }
    }

    private let settings: Settings
    private let onFrame: (CVPixelBuffer) -> Void
    private var stream: SCStream?
    private let lifecycle = DispatchQueue(label: "linka.capture.lifecycle")
    private var stopped = false
    private var onError: ((Error?) -> Void)?
    private var grayPool: CVPixelBufferPool?

    public init(settings: Settings, onFrame: @escaping (CVPixelBuffer) -> Void) {
        self.settings = settings
        self.onFrame = onFrame
        super.init()
    }

    public func start(selection: SCContentFilter? = nil, completion: @escaping (Error?) -> Void) {
        func begin(_ filter: SCContentFilter) {
            lifecycle.async {
                guard !self.stopped else { return }
                self.onError = completion
                do {
                    let s = try self.makeStream(filter: filter)
                    self.stream = s
                    s.startCapture { error in completion(error) }
                } catch { completion(error) }
            }
        }
        if let selection { begin(selection); return }
        findDisplay(settings.displayID, attempt: 0) { result in
            switch result {
            case .success(let display): begin(SCContentFilter(display: display, excludingWindows: []))
            case .failure(let error): completion(error)
            }
        }
    }

    private func makeStream(filter: SCContentFilter) throws -> SCStream {
        let config = SCStreamConfiguration()
        config.width = settings.width
        config.height = settings.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(settings.fps, 1)))
        config.queueDepth = 3
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = settings.showsCursor
        config.capturesAudio = false
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "linka.capture"))
        return s
    }

    private func findDisplay(_ id: CGDirectDisplayID, attempt: Int, completion: @escaping (Result<SCDisplay, Error>) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            if let error { completion(.failure(error)); return }
            if let display = content?.displays.first(where: { $0.displayID == id }) {
                completion(.success(display)); return
            }
            if attempt < 9 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    self.findDisplay(id, attempt: attempt + 1, completion: completion)
                }
            } else {
                completion(.failure(CaptureError.displayNotFound(id)))
            }
        }
    }

    public func stop() {
        lifecycle.async {
            self.stopped = true
            self.onError = nil
            self.stream?.stopCapture()
            self.stream = nil
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferGetImageBuffer(sample) != nil else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
        // Trackpad preview only. Copy luma into a small, reusable NV12 pool.
        // The system-owned capture surface is always read-only.
        if !settings.showsCursor, let gray = monochrome(pixelBuffer) { onFrame(gray) }
        else { onFrame(pixelBuffer) }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lifecycle.async { self.onError?(error) }
    }

    private func monochrome(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(src), height = CVPixelBufferGetHeight(src)
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              width == settings.width, height == settings.height else { return nil }
        if grayPool == nil {
            let attrs: [CFString: Any] = [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &grayPool)
        }
        var copy: CVPixelBuffer?
        guard let grayPool, CVPixelBufferPoolCreatePixelBuffer(nil, grayPool, &copy) == kCVReturnSuccess,
              let dst = copy, CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let input = CVPixelBufferGetBaseAddressOfPlane(src, 0),
              let output = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else { return nil }
        let a = CVPixelBufferGetBytesPerRowOfPlane(src, 0), b = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        for row in 0..<height { memcpy(output + row * b, input + row * a, width) }
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(dst, 1) * CVPixelBufferGetHeightOfPlane(dst, 1))
        return dst
    }
}

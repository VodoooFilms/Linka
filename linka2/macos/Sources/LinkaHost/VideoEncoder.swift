import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum EncoderError: Error, CustomStringConvertible {
    case create(OSStatus)
    public var description: String {
        switch self { case .create(let s): return "VTCompressionSessionCreate failed (\(s))" }
    }
}

/// Low-latency hardware H.264 encoder producing Annex-B access units with
/// in-band SPS/PPS on keyframes. One session at a time (single pipeline).
public final class VideoEncoder {
    public struct Output {
        public let accessUnit: Data
        public let keyframe: Bool
    }

    public let width: Int
    public let height: Int
    public private(set) var isHardware = false
    private var session: VTCompressionSession?
    private let onOutput: (Output) -> Void
    private let onDrop: () -> Void

    public init(width: Int, height: Int, fps: Int, bitrateKbps: Int, extendedDesktop: Bool = false,
                onOutput: @escaping (Output) -> Void, onDrop: @escaping () -> Void) throws {
        self.width = width; self.height = height
        self.onOutput = onOutput; self.onDrop = onDrop

        let specs: [[CFString: Any]] = [
            [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
             kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true],
            [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true],
            [:],
        ]
        var status: OSStatus = -1
        var hardwareRequired = false
        for spec in specs {
            var s: VTCompressionSession?
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if status == noErr, let s {
                session = s
                hardwareRequired = spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] != nil
                break
            }
        }
        guard let session else { throw EncoderError.create(status) }

        func set(_ key: CFString, _ value: Any) {
            let st = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if st != noErr { Log.debug("VTSessionSetProperty \(key) -> \(st)") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, fps * (extendedDesktop ? 3 : 30))
        set(kVTCompressionPropertyKey_AverageBitRate, bitrateKbps * 1000)
        let bytesPerSecond = bitrateKbps * 1000 / 8
        set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond * 3 / 2, 1] as CFArray)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, extendedDesktop ? kCFBooleanFalse! : kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanTrue!)

        var hw: CFBoolean?
        let hwStatus = withUnsafeMutablePointer(to: &hw) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: $0)
        }
        isHardware = hardwareRequired || (hwStatus == noErr && hw == kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { invalidate() }

    public func invalidate() {
        if let session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool) {
        guard let session else { onDrop(); return }
        let props: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let onOutput = self.onOutput
        let onDrop = self.onDrop
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let au = Self.annexB(sample) else {
                if status != noErr { Log.error("encode failed: \(status)") }
                onDrop()
                return
            }
            onOutput(au)
        }
        if status != noErr {
            Log.error("VTCompressionSessionEncodeFrame: \(status)")
            onDrop()
        }
    }

    // MARK: - AVCC → Annex-B

    private static let startCode = Data([0, 0, 0, 1])

    static func annexB(_ sample: CMSampleBuffer) -> Output? {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            keyframe = !notSync
        }
        var out = Data()
        var nalLengthSize: Int32 = 4
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLengthSize) == noErr else { return nil }
        if keyframe {
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr else { return nil }
                out.append(startCode)
                out.append(ptr, count: size)
            }
        }
        let total = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: total)
        let copied = avcc.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return nil }
        let lenSize = Int(nalLengthSize)
        var offset = 0
        out.reserveCapacity(out.count + total + 16)
        while offset + lenSize <= total {
            var nalLength = 0
            for i in 0..<lenSize { nalLength = nalLength << 8 | Int(avcc[offset + i]) }
            offset += lenSize
            guard nalLength > 0, offset + nalLength <= total else { break }
            out.append(startCode)
            out.append(avcc.subdata(in: offset..<offset + nalLength))
            offset += nalLength
        }
        return Output(accessUnit: out, keyframe: keyframe)
    }
}

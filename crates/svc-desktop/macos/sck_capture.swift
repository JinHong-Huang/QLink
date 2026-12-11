import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import ScreenCaptureKit
import VideoToolbox

private let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

enum VideoCodecMode: String {
    case hevc
    case h264
    case jpeg
}

/// Zero-copy Apple Silicon / Intel hardware HEVC (H.265) & H.264 encoder powered by VideoToolbox.
/// Consumes `ScreenCaptureKit` Full-Range NV12 `CVPixelBuffer` directly and outputs Annex-B NALUs (zero B-frames!).
/// - HEVC (default): supports native zero-scale 5K/6K Retina (`5120x2880`+) with razor-sharp text & 35% better compression.
/// - H.264 (auto-fallback): universal WebCodecs fallback capped within 4K (`3840x2160`).
final class HardwareVideoEncoder {
    private var session: VTCompressionSession?
    private var codecMode: VideoCodecMode
    private var curWidth: Int32 = 0
    private var curHeight: Int32 = 0
    private var targetFps: Int
    private var qualityInt: Int
    private var bitrateKbps: Int
    private var forceNextKey: Bool = true
    private var lastPtsUs: Int64 = 0
    private let startUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastPixelBuffer: CVPixelBuffer?
    private let inFlightLock = NSLock()
    private var inFlightCount: Int = 0
    private let encodeQueue = DispatchQueue(label: "qlink.vt.encode", qos: .userInteractive)
    private let onFrame: (UInt32, UInt32, UInt8, Data) -> Void

    init(
        codecMode: VideoCodecMode,
        fps: Int,
        qualityInt: Int,
        bitrateKbps: Int,
        onFrame: @escaping (UInt32, UInt32, UInt8, Data) -> Void
    ) {
        self.codecMode = (codecMode == .h264) ? .h264 : .hevc
        self.targetFps = max(1, min(120, fps))
        self.qualityInt = max(40, min(100, qualityInt))
        self.bitrateKbps = max(250, min(50_000, bitrateKbps))
        self.onFrame = onFrame
    }

    deinit {
        lastPixelBuffer = nil
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
    }

    func updateParams(fps: Int, qualityInt: Int, bitrateKbps: Int) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.targetFps = max(1, min(120, fps))
            self.qualityInt = max(40, min(100, qualityInt))
            self.bitrateKbps = max(250, min(50_000, bitrateKbps))
            if let s = self.session {
                self.applyDynamicProperties(s)
            }
        }
    }

    private func incrementInFlight(maxAllowed: Int) -> Bool {
        inFlightLock.lock()
        defer { inFlightLock.unlock() }
        if inFlightCount >= maxAllowed {
            return false
        }
        inFlightCount += 1
        return true
    }

    private func forceIncrementInFlight() {
        inFlightLock.lock()
        inFlightCount += 1
        inFlightLock.unlock()
    }

    private func decrementInFlight() {
        inFlightLock.lock()
        inFlightCount = max(0, inFlightCount - 1)
        inFlightLock.unlock()
    }

    func setCodecMode(_ mode: VideoCodecMode) {
        let target: VideoCodecMode = (mode == .h264) ? .h264 : .hevc
        encodeQueue.async { [weak self] in
            guard let self else { return }
            if self.codecMode != target {
                self.codecMode = target
                if let old = self.session {
                    VTCompressionSessionInvalidate(old)
                    self.session = nil
                }
                self.forceNextKey = true
                if let pb = self.lastPixelBuffer {
                    self.forceIncrementInFlight()
                    self.encodeOnQueue(pixelBuffer: pb)
                }
            }
        }
    }

    func requestKeyframe() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.forceNextKey = true
            // Even on a completely static screen, immediately emit a fresh IDR keyframe!
            if let pb = self.lastPixelBuffer {
                self.forceIncrementInFlight()
                self.encodeOnQueue(pixelBuffer: pb)
            }
        }
    }

    func encode(pixelBuffer: CVPixelBuffer) {
        guard incrementInFlight(maxAllowed: 2) else {
            return
        }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.encodeOnQueue(pixelBuffer: pixelBuffer)
        }
    }

    private func encodeOnQueue(pixelBuffer: CVPixelBuffer) {
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard w >= 16 && h >= 16 else {
            decrementInFlight()
            return
        }

        self.lastPixelBuffer = pixelBuffer
        if session == nil || w != curWidth || h != curHeight {
            rebuildSessionLocked(width: w, height: h)
        }
        guard let s = session else {
            decrementInFlight()
            return
        }

        let isForcedKey = self.forceNextKey
        self.forceNextKey = false

        let elapsedUs = Int64((DispatchTime.now().uptimeNanoseconds &- startUptimeNs) / 1000)
        let ptsUs = max(self.lastPtsUs + 1, elapsedUs)
        self.lastPtsUs = ptsUs
        let pts = CMTime(value: ptsUs, timescale: 1_000_000)

        let props: CFDictionary? = isForcedKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary)
            : nil

        let callback = self.onFrame
        let uW = UInt32(w)
        let uH = UInt32(h)
        let isHevc = (self.codecMode == .hevc)

        let encodeStatus = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime.invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            defer { self?.decrementInFlight() }
            guard status == noErr, let sb = sampleBuffer else { return }

            var isKey = true
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false),
                CFArrayGetCount(attachments) > 0
            {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
                let keyPtr = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
                if let val = CFDictionaryGetValue(dict, keyPtr) {
                    let cfBool = unsafeBitCast(val, to: CFBoolean.self)
                    isKey = !CFBooleanGetValue(cfBool)
                }
            }

            guard let blockBuf = CMSampleBufferGetDataBuffer(sb) else { return }
            let totalLen = CMBlockBufferGetDataLength(blockBuf)
            guard totalLen > 4 else { return }

            var annexB = Data(capacity: totalLen + 256)

            // Prepend VPS+SPS+PPS (HEVC) or SPS+PPS (H.264) before every IDR keyframe!
            if isKey, let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
                var paramCount: Int = 0
                if isHevc {
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        fmtDesc,
                        parameterSetIndex: 0,
                        parameterSetPointerOut: nil,
                        parameterSetSizeOut: nil,
                        parameterSetCountOut: &paramCount,
                        nalUnitHeaderLengthOut: nil
                    )
                    for i in 0..<paramCount {
                        var ptr: UnsafePointer<UInt8>?
                        var size: Int = 0
                        let rc = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                            fmtDesc,
                            parameterSetIndex: i,
                            parameterSetPointerOut: &ptr,
                            parameterSetSizeOut: &size,
                            parameterSetCountOut: nil,
                            nalUnitHeaderLengthOut: nil
                        )
                        if rc == noErr, let p = ptr, size > 0 {
                            annexB.append(contentsOf: startCode)
                            annexB.append(p, count: size)
                        }
                    }
                } else {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmtDesc,
                        parameterSetIndex: 0,
                        parameterSetPointerOut: nil,
                        parameterSetSizeOut: nil,
                        parameterSetCountOut: &paramCount,
                        nalUnitHeaderLengthOut: nil
                    )
                    for i in 0..<paramCount {
                        var ptr: UnsafePointer<UInt8>?
                        var size: Int = 0
                        let rc = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            fmtDesc,
                            parameterSetIndex: i,
                            parameterSetPointerOut: &ptr,
                            parameterSetSizeOut: &size,
                            parameterSetCountOut: nil,
                            nalUnitHeaderLengthOut: nil
                        )
                        if rc == noErr, let p = ptr, size > 0 {
                            annexB.append(contentsOf: startCode)
                            annexB.append(p, count: size)
                        }
                    }
                }
            }

            // Copy contiguous length-prefixed bytes and rewrite 4-byte BE lengths into Annex-B start codes.
            var rawBytes = [UInt8](repeating: 0, count: totalLen)
            let copyStatus = CMBlockBufferCopyDataBytes(
                blockBuf,
                atOffset: 0,
                dataLength: totalLen,
                destination: &rawBytes
            )
            guard copyStatus == noErr else { return }

            var offset = 0
            while offset + 4 <= totalLen {
                let naluLen =
                    (Int(rawBytes[offset]) << 24)
                    | (Int(rawBytes[offset + 1]) << 16)
                    | (Int(rawBytes[offset + 2]) << 8)
                    | Int(rawBytes[offset + 3])
                offset += 4
                if naluLen <= 0 || offset + naluLen > totalLen {
                    break
                }
                annexB.append(contentsOf: startCode)
                rawBytes.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        annexB.append(base.advanced(by: offset), count: naluLen)
                    }
                }
                offset += naluLen
            }

            if !annexB.isEmpty {
                let kindByte: UInt8 = isHevc ? (isKey ? 3 : 4) : (isKey ? 1 : 2)
                callback(uW, uH, kindByte, annexB)
            }
        }
        if encodeStatus != noErr {
            decrementInFlight()
        }
    }

    private func rebuildSessionLocked(width: Int32, height: Int32) {
        if let old = session {
            VTCompressionSessionInvalidate(old)
            session = nil
        }
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let vtCodec: CMVideoCodecType = (codecMode == .hevc)
            ? kCMVideoCodecType_HEVC
            : kCMVideoCodecType_H264
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: width,
            height: height,
            codecType: vtCodec,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let s = newSession else {
            // If HEVC fails on older Intel Mac hardware, transparently fall back to H.264!
            if codecMode == .hevc {
                codecMode = .h264
                rebuildSessionLocked(width: width, height: height)
                return
            }
            fputs("VideoToolbox create failed: \(status)\n", stderr)
            return
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1))
        VTSessionSetProperty(
            s,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: (codecMode == .hevc)
                ? kVTProfileLevel_HEVC_Main_AutoLevel
                : kVTProfileLevel_H264_Baseline_AutoLevel
        )
        // Accurate Rec.709 color tagging prevents desktop text / white backgrounds from shifting or washing out.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        // Longer GOP (10s) avoids wasting bitrate spamming keyframes; instant PLI handles late-joiners & recovery!
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 10.0))
        applyDynamicProperties(s)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        curWidth = width
        curHeight = height
        forceNextKey = true
    }

    private func applyDynamicProperties(_ s: VTCompressionSession) {
        let bps = bitrateKbps * 1000
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        // Always enforce a 1-second DataRateLimits ceiling so 2K/4K keyframes and rapid motion
        // cannot burst 50-120 Mbps and overflow Linux's default UDP receive buffer.
        let burstMult = (qualityInt >= 88) ? 2.0 : 1.5
        let maxBytesPerSec = max(128_000, Int(Double(bps) / 8.0 * burstMult))
        VTSessionSetProperty(
            s,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: [NSNumber(value: maxBytesPerSec), NSNumber(value: 1)] as CFArray
        )
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: targetFps))
        VTSessionSetProperty(
            s,
            key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
            value: NSNumber(value: max(40, targetFps * 8))
        )
    }
}

final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private var useJpeg: Bool
    private var ciContext: CIContext?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var quality: CGFloat
    private var lastFps: Int
    private var lastQualityInt: Int
    private var lastBitrateKbps: Int
    private let qualityLock = NSLock()
    private let writeLock = NSLock()
    private let outHandle = FileHandle.standardOutput
    private var videoEncoder: HardwareVideoEncoder?

    init(codecMode: VideoCodecMode, fps: Int, qualityInt: Int, bitrateKbps: Int) {
        self.useJpeg = (codecMode == .jpeg)
        self.quality = CGFloat(qualityInt) / 100.0
        self.lastFps = fps
        self.lastQualityInt = qualityInt
        self.lastBitrateKbps = bitrateKbps
        if !useJpeg {
            self.ciContext = nil
        } else if let dev = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: dev, options: [.useSoftwareRenderer: false])
        } else {
            self.ciContext = CIContext(options: nil)
        }
        super.init()
        if !useJpeg {
            self.videoEncoder = HardwareVideoEncoder(
                codecMode: codecMode,
                fps: fps,
                qualityInt: qualityInt,
                bitrateKbps: bitrateKbps
            ) { [weak self] w, h, kind, payload in
                self?.emitPacket(width: w, height: h, kind: kind, payload: payload)
            }
        }
    }

    func updateTuning(fps: Int, qualityInt: Int, bitrateKbps: Int) {
        qualityLock.lock()
        self.quality = CGFloat(qualityInt) / 100.0
        self.lastFps = fps
        self.lastQualityInt = qualityInt
        self.lastBitrateKbps = bitrateKbps
        let enc = self.videoEncoder
        qualityLock.unlock()
        enc?.updateParams(fps: fps, qualityInt: qualityInt, bitrateKbps: bitrateKbps)
    }

    func setCodecMode(_ mode: VideoCodecMode) {
        qualityLock.lock()
        if mode == .jpeg {
            self.useJpeg = true
            if self.ciContext == nil {
                if let dev = MTLCreateSystemDefaultDevice() {
                    self.ciContext = CIContext(mtlDevice: dev, options: [.useSoftwareRenderer: false])
                } else {
                    self.ciContext = CIContext(options: nil)
                }
            }
            qualityLock.unlock()
            return
        }
        self.useJpeg = false
        if self.videoEncoder == nil {
            self.videoEncoder = HardwareVideoEncoder(
                codecMode: mode,
                fps: self.lastFps,
                qualityInt: self.lastQualityInt,
                bitrateKbps: self.lastBitrateKbps
            ) { [weak self] w, h, kind, payload in
                self?.emitPacket(width: w, height: h, kind: kind, payload: payload)
            }
            qualityLock.unlock()
            return
        }
        let enc = self.videoEncoder
        qualityLock.unlock()
        enc?.setCodecMode(mode)
    }

    func requestKeyframe() {
        qualityLock.lock()
        let enc = self.videoEncoder
        qualityLock.unlock()
        enc?.requestKeyframe()
    }

    private func emitPacket(width: UInt32, height: UInt32, kind: UInt8, payload: Data) {
        var header = Data(capacity: 16)
        var wBE = width.bigEndian
        var hBE = height.bigEndian
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &wBE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenBE) { header.append(contentsOf: $0) }
        header.append(kind)
        header.append(0)
        header.append(0)
        header.append(0)

        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try outHandle.write(contentsOf: header)
            try outHandle.write(contentsOf: payload)
        } catch {
            exit(0)
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        guard sampleBuffer.isValid else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: rawStatus),
            status != .complete
        {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        qualityLock.lock()
        let isJpeg = self.useJpeg
        let curQ = self.quality
        let ctx = self.ciContext
        let enc = self.videoEncoder
        qualityLock.unlock()

        if !isJpeg {
            enc?.encode(pixelBuffer: pixelBuffer)
            return
        }

        guard let ctx else { return }

        let w = UInt32(CVPixelBufferGetWidth(pixelBuffer))
        let h = UInt32(CVPixelBufferGetHeight(pixelBuffer))
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(
                rawValue: kCGImageDestinationLossyCompressionQuality as String
            ): curQ
        ]
        guard let jpegData = ctx.jpegRepresentation(
            of: ciImage, colorSpace: colorSpace, options: options
        ) else {
            return
        }
        emitPacket(width: w, height: h, kind: 0, payload: jpegData)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let desc = error.localizedDescription
        let nsErr = error as NSError
        if isPermissionError(desc: desc, code: nsErr.code) {
            fputs("QLINK_CAPTURE_ERROR:permission_denied:\(desc)\n", stderr)
        } else {
            fputs("QLINK_CAPTURE_ERROR:capture_failed:\(desc)\n", stderr)
        }
        fputs("ScreenCaptureKit stopped: \(desc)\n", stderr)
        exit(2)
    }
}

private func isPermissionError(desc: String, code: Int) -> Bool {
    if code == -3801 || code == -3802 || code == -3817 {
        return true
    }
    return desc.localizedCaseInsensitiveContains("tcc")
        || desc.contains("拒绝")
        || desc.localizedCaseInsensitiveContains("declined")
        || desc.localizedCaseInsensitiveContains("permission")
}

func makeConfig(srcW: Int, srcH: Int, maxWidth: Int, fps: Int, codecMode: VideoCodecMode) -> SCStreamConfiguration {
    var outW = srcW
    var outH = srcH
    if maxWidth > 0 && srcW > maxWidth {
        outW = maxWidth
        outH = max(2, (srcH * maxWidth) / max(1, srcW))
    }
    // Cap within hardware decoder ceilings:
    // - HEVC (H.265): supports up to 6K/8K (6144x3456), so 5K Retina (5120x2880) streams 100% UNSCALED 1:1!
    // - H.264 (AVC): hardware decoders cap at Level 5.2 (4K: 3840x2160).
    if codecMode == .h264 {
        let maxW = 3840
        let maxH = 2160
        if outW > maxW || outH > maxH {
            let scale = min(Double(maxW) / Double(max(1, outW)), Double(maxH) / Double(max(1, outH)))
            outW = max(16, Int((Double(outW) * scale).rounded()))
            outH = max(16, Int((Double(outH) * scale).rounded()))
        }
    } else if codecMode == .hevc {
        let maxW = 6144
        let maxH = 3456
        if outW > maxW || outH > maxH {
            let scale = min(Double(maxW) / Double(max(1, outW)), Double(maxH) / Double(max(1, outH)))
            outW = max(16, Int((Double(outW) * scale).rounded()))
            outH = max(16, Int((Double(outH) * scale).rounded()))
        }
    }
    outW = max(16, (outW / 2) * 2)
    outH = max(16, (outH / 2) * 2)

    let clampedFps = max(1, min(1000, fps))
    let cfg = SCStreamConfiguration()
    cfg.width = outW
    cfg.height = outH
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clampedFps))
    cfg.pixelFormat = (codecMode == .jpeg)
        ? kCVPixelFormatType_32BGRA
        : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    cfg.colorSpaceName = CGColorSpace.sRGB
    cfg.showsCursor = true
    cfg.queueDepth = 8
    cfg.scalesToFit = true
    return cfg
}

func defaultBitrateKbps(maxWidth: Int, fps: Int, quality: Int) -> Int {
    let base: Double
    if maxWidth == 0 {
        base = 32_000.0
    } else if maxWidth <= 720 {
        base = 900.0
    } else if maxWidth <= 1024 {
        base = 1_800.0
    } else if maxWidth <= 1500 {
        base = 3_800.0
    } else if maxWidth <= 2100 {
        base = 8_500.0
    } else if maxWidth <= 2800 {
        base = 16_000.0
    } else {
        base = 26_000.0
    }
    let fpsScale = pow(Double(max(5, min(120, fps))) / 60.0, 0.45)
    let qScale = max(0.60, min(1.45, Double(max(40, min(100, quality))) / 88.0))
    return max(250, min(50_000, Int((base * fpsScale * qScale).rounded())))
}

func runCapture() async {
    let args = CommandLine.arguments
    let kind = args.count > 1 ? args[1] : "screen"
    let targetId = args.count > 2 ? (UInt64(args[2]) ?? 0) : 0
    var curMaxWidth = args.count > 3 ? (Int(args[3]) ?? 0) : 0
    var curFps = args.count > 4 ? max(1, min(1000, Int(args[4]) ?? 60)) : 60
    var curQualityInt = args.count > 5 ? max(30, min(100, Int(args[5]) ?? 94)) : 94
    let codecArg = args.count > 6 ? args[6].lowercased() : "hevc"
    var curCodecMode: VideoCodecMode = VideoCodecMode(rawValue: codecArg) ?? .hevc
    let initBitrate = args.count > 7
        ? (Int(args[7]) ?? defaultBitrateKbps(maxWidth: curMaxWidth, fps: curFps, quality: curQualityInt))
        : defaultBitrateKbps(maxWidth: curMaxWidth, fps: curFps, quality: curQualityInt)

    signal(SIGPIPE, SIG_IGN)

    do {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )

        let filter: SCContentFilter
        let srcW: Int
        let srcH: Int

        if kind == "window" {
            guard let win = content.windows.first(where: { UInt64($0.windowID) == targetId }) else {
                fputs("QLINK_CAPTURE_ERROR:no_display:Window \(targetId) not found\n", stderr)
                fputs("Window \(targetId) not found\n", stderr)
                exit(3)
            }
            filter = SCContentFilter(desktopIndependentWindow: win)
            let scale = await MainActor.run {
                Int(NSScreen.main?.backingScaleFactor ?? 2.0)
            }
            srcW = max(16, Int(win.frame.width) * scale)
            srcH = max(16, Int(win.frame.height) * scale)
        } else {
            let idx = Int(targetId)
            guard !content.displays.isEmpty else {
                fputs("QLINK_CAPTURE_ERROR:no_display:No displays available\n", stderr)
                fputs("No displays available\n", stderr)
                exit(3)
            }
            let display = idx < content.displays.count ? content.displays[idx] : content.displays[0]
            filter = SCContentFilter(display: display, excludingWindows: [])
            let scale: Int = await MainActor.run {
                if let scr = NSScreen.screens.first(where: {
                    let num = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                    return num == display.displayID
                }) {
                    return max(1, Int(scr.backingScaleFactor.rounded()))
                }
                return 2
            }
            srcW = display.width * scale
            srcH = display.height * scale
        }

        let cfg = makeConfig(srcW: srcW, srcH: srcH, maxWidth: curMaxWidth, fps: curFps, codecMode: curCodecMode)
        let output = StreamOutput(
            codecMode: curCodecMode,
            fps: curFps,
            qualityInt: curQualityInt,
            bitrateKbps: initBitrate
        )
        let queue = DispatchQueue(label: "qlink.sck.capture", qos: .userInteractive)
        let stream = SCStream(filter: filter, configuration: cfg, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()

        // Listen on stdin on a dedicated thread for live zero-flicker tuning, PLI keyframes & codec switches:
        // - `SET <maxWidth> <fps> <quality> [bitrateKbps]`
        // - `CODEC <hevc|h264>`
        // - `KEYFRAME`
        let cmdQueue = DispatchQueue(label: "qlink.sck.cmd")
        Thread.detachNewThread {
            while let line = readLine() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "KEYFRAME" {
                    output.requestKeyframe()
                    continue
                }
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 && parts[0] == "CODEC",
                    let nextMode = VideoCodecMode(rawValue: String(parts[1]).lowercased())
                {
                    cmdQueue.async {
                        curCodecMode = nextMode
                        output.setCodecMode(nextMode)
                        let newCfg = makeConfig(srcW: srcW, srcH: srcH, maxWidth: curMaxWidth, fps: curFps, codecMode: curCodecMode)
                        Task {
                            try? await stream.updateConfiguration(newCfg)
                        }
                    }
                    continue
                }
                if parts.count >= 4 && parts[0] == "SET",
                    let mw = Int(parts[1]),
                    let nf = Int(parts[2]),
                    let nq = Int(parts[3])
                {
                    let qClamped = max(30, min(100, nq))
                    let br = parts.count >= 5
                        ? (Int(parts[4]) ?? defaultBitrateKbps(maxWidth: mw, fps: nf, quality: qClamped))
                        : defaultBitrateKbps(maxWidth: mw, fps: nf, quality: qClamped)
                    cmdQueue.async {
                        curMaxWidth = mw
                        curFps = nf
                        curQualityInt = qClamped
                        output.updateTuning(
                            fps: nf,
                            qualityInt: qClamped,
                            bitrateKbps: br
                        )
                        let newCfg = makeConfig(srcW: srcW, srcH: srcH, maxWidth: mw, fps: nf, codecMode: curCodecMode)
                        Task {
                            try? await stream.updateConfiguration(newCfg)
                        }
                    }
                }
            }
            // Parent closed stdin -> exit cleanly to prevent orphan capture helpers.
            exit(0)
        }

        while true {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    } catch {
        let desc = error.localizedDescription
        let nsErr = error as NSError
        if isPermissionError(desc: desc, code: nsErr.code) {
            fputs("QLINK_CAPTURE_ERROR:permission_denied:\(desc)\n", stderr)
        } else {
            fputs("QLINK_CAPTURE_ERROR:capture_failed:\(desc)\n", stderr)
        }
        fputs("ScreenCaptureKit init failed: \(desc)\n", stderr)
        exit(1)
    }
}

Task {
    await runCapture()
    exit(0)
}
let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
RunLoop.main.add(keepAlive, forMode: .default)
while true {
    RunLoop.main.run(mode: .default, before: .distantFuture)
}

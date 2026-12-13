import ApplicationServices
import Cocoa
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import FlutterMacOS
import ImageIO
import VideoToolbox
import desktop_multi_window

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerQlinkWindowChannel(controller: flutterViewController)
    registerQlinkDesktopRemotePlugin(controller: flutterViewController)

    FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
      RegisterGeneratedPlugins(registry: controller)
      registerQlinkWindowChannel(controller: controller)
      registerQlinkDesktopRemotePlugin(controller: controller)
    }

    super.awakeFromNib()
  }
}

private func registerQlinkWindowChannel(controller: FlutterViewController) {
  let channel = FlutterMethodChannel(
    name: "qlink/window",
    binaryMessenger: controller.engine.binaryMessenger
  )
  channel.setMethodCallHandler { [weak controller] call, result in
    DispatchQueue.main.async {
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "checkMacPermissions":
        result([
          "screenRecording": CGPreflightScreenCaptureAccess(),
          "accessibility": AXIsProcessTrusted(),
        ])
        return
      case "requestScreenRecording":
        result(CGRequestScreenCaptureAccess())
        return
      case "openPrivacySettings":
        let pane = (args?["pane"] as? String) ?? "screen"
        let anchor = pane == "accessibility"
          ? "Privacy_Accessibility"
          : "Privacy_ScreenCapture"
        if let url = URL(
          string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ) {
          result(NSWorkspace.shared.open(url))
        } else {
          result(false)
        }
        return
      default:
        break
      }
      guard let window = controller?.view.window else {
        result(nil)
        return
      }
      switch call.method {
      case "setTitle":
        if let title = args?["title"] as? String {
          window.title = title
        }
        result(nil)
      case "setSize":
        let w = (args?["width"] as? NSNumber)?.doubleValue ?? 800
        let h = (args?["height"] as? NSNumber)?.doubleValue ?? 600
        let center = (args?["center"] as? NSNumber)?.boolValue ?? false
        window.setContentSize(NSSize(width: w, height: h))
        if center {
          window.center()
        }
        result(nil)
      case "focus":
        window.makeKeyAndOrderFront(nil)
        window.setIsVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        result(nil)
      case "toggleFullscreen":
        window.toggleFullScreen(nil)
        result(nil)
      case "close":
        window.close()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// MARK: - In-Process Rust FFI + Zero-Copy VideoToolbox FlutterTexture

private var qlinkRemotePluginAssocKey: UInt8 = 0

private func registerQlinkDesktopRemotePlugin(controller: FlutterViewController) {
  let plugin = QlinkMacRemotePlugin(controller: controller)
  objc_setAssociatedObject(
    controller,
    &qlinkRemotePluginAssocKey,
    plugin,
    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
  )
}

private final class QlinkFfiBridgeApi {
  typealias CStrCb = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
  typealias VideoCb = @convention(c) (
    UnsafeMutableRawPointer?,
    UInt8,
    UInt32,
    UInt32,
    UInt32,
    UnsafePointer<UInt8>?,
    Int
  ) -> Void

  typealias StartRawFn = @convention(c) (
    UnsafePointer<CChar>?,
    UnsafeMutableRawPointer?,
    CStrCb?,
    VideoCb?,
    CStrCb?,
    CStrCb?,
    CStrCb?
  ) -> UInt64
  typealias StopFn = @convention(c) (UInt64) -> Void
  typealias MouseMoveFn = @convention(c) (UInt64, Int32, Int32, Bool) -> Void
  typealias StrHandleFn = @convention(c) (UInt64, UnsafePointer<CChar>?) -> Void
  typealias KeyframeFn = @convention(c) (UInt64) -> Void

  static let shared: QlinkFfiBridgeApi? = QlinkFfiBridgeApi()

  let startRaw: StartRawFn
  let stopSession: StopFn
  let sendMouseMove: MouseMoveFn
  let sendInputJson: StrHandleFn
  let sendPolicyJson: StrHandleFn
  let requestKeyframe: KeyframeFn

  private init?() {
    guard let handle = QlinkFfiBridgeApi.openLibrary() else {
      return nil
    }
    guard
      let pStart = dlsym(handle, "qlink_ffi_start_session_raw"),
      let pStop = dlsym(handle, "qlink_ffi_stop_session"),
      let pMove = dlsym(handle, "qlink_ffi_send_mouse_move"),
      let pInput = dlsym(handle, "qlink_ffi_send_input_json"),
      let pPolicy = dlsym(handle, "qlink_ffi_send_policy_json"),
      let pKf = dlsym(handle, "qlink_ffi_request_keyframe")
    else {
      return nil
    }
    startRaw = unsafeBitCast(pStart, to: StartRawFn.self)
    stopSession = unsafeBitCast(pStop, to: StopFn.self)
    sendMouseMove = unsafeBitCast(pMove, to: MouseMoveFn.self)
    sendInputJson = unsafeBitCast(pInput, to: StrHandleFn.self)
    sendPolicyJson = unsafeBitCast(pPolicy, to: StrHandleFn.self)
    requestKeyframe = unsafeBitCast(pKf, to: KeyframeFn.self)
  }

  private static func openLibrary() -> UnsafeMutableRawPointer? {
    var candidates: [String] = []
    if let envDir = ProcessInfo.processInfo.environment["QLINK_BIN_DIR"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !envDir.isEmpty
    {
      candidates.append((envDir as NSString).appendingPathComponent("libqlink_ffi.dylib"))
    }
    if let exe = Bundle.main.executablePath {
      let exeDir = (exe as NSString).deletingLastPathComponent
      candidates.append((exeDir as NSString).appendingPathComponent("libqlink_ffi.dylib"))
    }
    var starts: [String] = [FileManager.default.currentDirectoryPath]
    if let exe = Bundle.main.executablePath {
      starts.append((exe as NSString).deletingLastPathComponent)
    }
    for s in starts {
      var cur = URL(fileURLWithPath: s).standardizedFileURL
      for _ in 0..<12 {
        candidates.append(
          cur.appendingPathComponent("target/release/libqlink_ffi.dylib").path
        )
        candidates.append(
          cur.appendingPathComponent("target/debug/libqlink_ffi.dylib").path
        )
        let parent = cur.deletingLastPathComponent()
        if parent.path == cur.path { break }
        cur = parent
      }
    }
    for path in candidates where FileManager.default.fileExists(atPath: path) {
      if let lib = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
        return lib
      }
    }
    return dlopen("libqlink_ffi.dylib", RTLD_NOW | RTLD_LOCAL)
  }
}

private final class QlinkMacVideoTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latestBuffer: CVPixelBuffer?

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let pb = latestBuffer else { return nil }
    return Unmanaged.passRetained(pb)
  }

  func updatePixelBuffer(_ pb: CVPixelBuffer) {
    lock.lock()
    latestBuffer = pb
    lock.unlock()
  }

  func clear() {
    lock.lock()
    latestBuffer = nil
    lock.unlock()
  }
}

private final class QlinkMacHardwareDecoder {
  private let texture: QlinkMacVideoTexture
  private weak var registry: FlutterTextureRegistry?
  private let textureId: Int64
  private let queue = DispatchQueue(label: "qlink.mac.vdec", qos: .userInteractive)
  private let onSize: (Int, Int, String) -> Void
  private let onRequestKeyframe: () -> Void
  private let onCodecFallback: (String) -> Void
  private let onLog: (String, String) -> Void
  private let onError: (String) -> Void

  private var session: VTDecompressionSession?
  private var fmtDesc: CMVideoFormatDescription?
  private var activeMode: String = ""
  private var lastW: Int = 0
  private var lastH: Int = 0
  private var lastLabel: String = ""
  private var waitingForKey: Bool = true
  private var hevcFailed: Bool = false
  private var requestedH264: Bool = false
  private var requestedJpeg: Bool = false
  private var requestedJpegAtNs: UInt64 = 0
  private var h264ConsecutiveErrors: Int = 0
  private var totalDecodedFrames: Int = 0
  private var emittedDecodeError: Bool = false
  private var loggedFirstFrame: Bool = false
  private var lastKfRequestNs: UInt64 = 0
  private var preferHardware: Bool = true
  private var usingHardware: Bool = true
  private var disposed: Bool = false

  init(
    texture: QlinkMacVideoTexture,
    registry: FlutterTextureRegistry,
    textureId: Int64,
    onSize: @escaping (Int, Int, String) -> Void,
    onRequestKeyframe: @escaping () -> Void,
    onCodecFallback: @escaping (String) -> Void,
    onLog: @escaping (String, String) -> Void,
    onError: @escaping (String) -> Void
  ) {
    self.texture = texture
    self.registry = registry
    self.textureId = textureId
    self.onSize = onSize
    self.onRequestKeyframe = onRequestKeyframe
    self.onCodecFallback = onCodecFallback
    self.onLog = onLog
    self.onError = onError
  }

  func submitFrame(kind: UInt8, width: Int, height: Int, payload: Data) {
    queue.async { [weak self] in
      self?.decodeOnQueue(kind: kind, width: width, height: height, payload: payload)
    }
  }

  func releaseDecoder() {
    queue.sync {
      disposed = true
      destroySession()
      texture.clear()
    }
  }

  func resetCodecFallback() {
    queue.async { [weak self] in
      guard let self, !self.disposed else { return }
      self.hevcFailed = false
      self.requestedH264 = false
      self.requestedJpeg = false
      self.h264ConsecutiveErrors = 0
      self.waitingForKey = true
    }
  }

  func setDecoderMode(_ mode: String) {
    let wantHw = (mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "software")
    queue.async { [weak self] in
      guard let self, !self.disposed else { return }
      self.preferHardware = wantHw
      self.hevcFailed = false
      self.requestedH264 = false
      self.requestedJpeg = false
      self.h264ConsecutiveErrors = 0
      self.destroySession()
      self.onLog("info", "Decoder mode switched to \(wantHw ? "hardware-preferred" : "software-forced")")
      self.onRequestKeyframe()
    }
  }

  private func destroySession() {
    if let s = session {
      VTDecompressionSessionWaitForAsynchronousFrames(s)
      VTDecompressionSessionInvalidate(s)
      session = nil
    }
    fmtDesc = nil
    activeMode = ""
    waitingForKey = true
  }

  private func throttledKeyframeRequest() {
    let now = DispatchTime.now().uptimeNanoseconds
    if now &- lastKfRequestNs >= 800_000_000 {
      lastKfRequestNs = now
      onRequestKeyframe()
    }
  }

  private func publishPixelBuffer(_ pb: CVPixelBuffer, label: String) {
    if disposed { return }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    texture.updatePixelBuffer(pb)
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.disposed else { return }
      self.registry?.textureFrameAvailable(self.textureId)
    }
    if w != lastW || h != lastH || label != lastLabel {
      lastW = w
      lastH = h
      lastLabel = label
      onSize(w, h, label)
    }
  }

  private func decodeOnQueue(kind: UInt8, width: Int, height: Int, payload: Data) {
    if disposed { return }
    if !loggedFirstFrame {
      loggedFirstFrame = true
      onLog("info", "First video frame kind=\(kind) size=\(width)x\(height) bytes=\(payload.count)")
    }
    if kind == 0 {
      h264ConsecutiveErrors = 0
      totalDecodedFrames += 1
      requestedJpeg = false
      decodeJpeg(payload)
      return
    }

    let isHevc = (kind == 3 || kind == 4)
    let isKey = (kind == 1 || kind == 3)
    if isHevc && hevcFailed {
      if !requestedH264 {
        requestedH264 = true
        onCodecFallback("h264")
      }
      return
    }
    if !isHevc && requestedJpeg {
      let now = DispatchTime.now().uptimeNanoseconds
      if now &- requestedJpegAtNs >= 2_000_000_000 {
        requestedJpegAtNs = now
        onCodecFallback("jpeg")
      }
      return
    }
    if !isKey && waitingForKey {
      return
    }

    let nals = splitAnnexBNals(payload)
    if nals.isEmpty { return }

    if isHevc {
      let vps = nals.first { !$0.isEmpty && (($0[0] >> 1) & 0x3F) == 32 }
      let sps = nals.first { !$0.isEmpty && (($0[0] >> 1) & 0x3F) == 33 }
      let pps = nals.first { !$0.isEmpty && (($0[0] >> 1) & 0x3F) == 34 }
      if isKey, let vps, let sps, let pps {
        if !configureHevc(vps: vps, sps: sps, pps: pps) {
          hevcFailed = true
          if !requestedH264 {
            requestedH264 = true
            onLog("warn", "VideoToolbox HEVC unsupported or failed, switching to H.264")
            onCodecFallback("h264")
          }
          return
        }
      } else if activeMode != "hevc" || session == nil {
        throttledKeyframeRequest()
        return
      }
      let sliceNals = nals.filter {
        guard let b = $0.first, !$0.isEmpty else { return false }
        let t = (b >> 1) & 0x3F
        return t != 32 && t != 33 && t != 34
      }
      if !sliceNals.isEmpty {
        decodeVclNals(
          sliceNals,
          label: usingHardware ? "HEVC 硬解" : "HEVC 软解",
          allowJpegFallback: false
        )
      }
    } else {
      let sps = nals.first { !$0.isEmpty && ($0[0] & 0x1F) == 7 }
      let pps = nals.first { !$0.isEmpty && ($0[0] & 0x1F) == 8 }
      if isKey, let sps, let pps {
        if !configureH264(sps: sps, pps: pps) {
          recordH264Failure(reason: "configureH264 returned false")
          return
        }
      } else if activeMode != "h264" || session == nil {
        throttledKeyframeRequest()
        return
      }
      let sliceNals = nals.filter {
        guard let b = $0.first, !$0.isEmpty else { return false }
        let t = b & 0x1F
        return t != 7 && t != 8 && t != 9 && t != 10 && t != 11 && t != 12
      }
      if !sliceNals.isEmpty {
        decodeVclNals(
          sliceNals,
          label: usingHardware ? "H.264 硬解" : "H.264 软解",
          allowJpegFallback: true
        )
      }
    }
  }

  private func recordH264Failure(reason: String) {
    h264ConsecutiveErrors += 1
    onLog("warn", "H.264 decode warning (\(h264ConsecutiveErrors)): \(reason)")
    waitingForKey = true
    if h264ConsecutiveErrors >= 3 && !requestedJpeg {
      requestedJpeg = true
      requestedJpegAtNs = DispatchTime.now().uptimeNanoseconds
      onLog("warn", "VideoToolbox H.264 failed repeatedly, requesting JPEG fallback")
      onCodecFallback("jpeg")
    } else {
      throttledKeyframeRequest()
    }
    if h264ConsecutiveErrors >= 6 && totalDecodedFrames == 0 && !emittedDecodeError {
      emittedDecodeError = true
      onError("视频硬件解码失败（\(reason)）。若被控端为 Linux Wayland，请确认被控端屏幕采集权限与网络连通性。")
    }
  }

  private func splitAnnexBNals(_ data: Data) -> [Data] {
    var out: [Data] = []
    let count = data.count
    var start = -1
    var i = 0
    while i < count {
      if i + 3 < count && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1 {
        if start >= 0 && start < i {
          out.append(data.subdata(in: start..<i))
        }
        start = i + 4
        i += 4
        continue
      }
      if i + 2 < count && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
        if start >= 0 && start < i {
          out.append(data.subdata(in: start..<i))
        }
        start = i + 3
        i += 3
        continue
      }
      i += 1
    }
    if start >= 0 && start < count {
      out.append(data.subdata(in: start..<count))
    }
    return out
  }

  private func configureHevc(vps: Data, sps: Data, pps: Data) -> Bool {
    guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { return false }
    var newFmt: CMVideoFormatDescription?
    var st: OSStatus = -1
    vps.withUnsafeBytes { vpsBuf in
      sps.withUnsafeBytes { spsBuf in
        pps.withUnsafeBytes { ppsBuf in
          guard
            let vpsPtr = vpsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
          else { return }
          var ptrs = [vpsPtr, spsPtr, ppsPtr]
          var sizes = [vps.count, sps.count, pps.count]
          st = ptrs.withUnsafeMutableBufferPointer { pBuf in
            sizes.withUnsafeMutableBufferPointer { sBuf in
              guard let pBase = pBuf.baseAddress, let sBase = sBuf.baseAddress else {
                return -1
              }
              return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil,
                parameterSetCount: 3,
                parameterSetPointers: pBase,
                parameterSetSizes: sBase,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &newFmt
              )
            }
          }
        }
      }
    }
    guard st == noErr, let nf = newFmt else {
      onLog("warn", "HEVC format desc failed OSStatus=\(st)")
      return false
    }
    if activeMode == "hevc", session != nil, let existing = fmtDesc {
      let existingDims = CMVideoFormatDescriptionGetDimensions(existing)
      let newDims = CMVideoFormatDescriptionGetDimensions(nf)
      if existingDims.width == newDims.width && existingDims.height == newDims.height {
        return true
      }
    }
    return rebuildDecompressionSession(fmt: nf, mode: "hevc")
  }

  private func configureH264(sps: Data, pps: Data) -> Bool {
    guard !sps.isEmpty, !pps.isEmpty else { return false }
    var newFmt: CMVideoFormatDescription?
    var st: OSStatus = -1
    sps.withUnsafeBytes { spsBuf in
      pps.withUnsafeBytes { ppsBuf in
        guard
          let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
          let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
        else { return }
        var ptrs = [spsPtr, ppsPtr]
        var sizes = [sps.count, pps.count]
        st = ptrs.withUnsafeMutableBufferPointer { pBuf in
          sizes.withUnsafeMutableBufferPointer { sBuf in
            guard let pBase = pBuf.baseAddress, let sBase = sBuf.baseAddress else {
              return -1
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
              allocator: nil,
              parameterSetCount: 2,
              parameterSetPointers: pBase,
              parameterSetSizes: sBase,
              nalUnitHeaderLength: 4,
              formatDescriptionOut: &newFmt
            )
          }
        }
      }
    }
    guard st == noErr, let nf = newFmt else {
      onLog("warn", "H.264 format desc failed OSStatus=\(st) (sps=\(sps.count)B pps=\(pps.count)B)")
      return false
    }
    if activeMode == "h264", session != nil, let existing = fmtDesc {
      let existingDims = CMVideoFormatDescriptionGetDimensions(existing)
      let newDims = CMVideoFormatDescriptionGetDimensions(nf)
      if existingDims.width == newDims.width && existingDims.height == newDims.height {
        return true
      }
    }
    return rebuildDecompressionSession(fmt: nf, mode: "h264")
  }

  private func rebuildDecompressionSession(fmt: CMVideoFormatDescription, mode: String) -> Bool {
    destroySession()
    let attrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    ]
    let decoderSpec: [CFString: Any] = [
      kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: preferHardware,
    ]
    var vtSession: VTDecompressionSession?
    let st = VTDecompressionSessionCreate(
      allocator: nil,
      formatDescription: fmt,
      decoderSpecification: decoderSpec as CFDictionary,
      imageBufferAttributes: attrs as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &vtSession
    )
    guard st == noErr, let s = vtSession else {
      onLog("error", "VTDecompressionSessionCreate(\(mode)) failed OSStatus=\(st)")
      return false
    }
    VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    var hwRef: Unmanaged<CFBoolean>?
    let hwSt = withUnsafeMutablePointer(to: &hwRef) { ptr in
      VTSessionCopyProperty(
        s,
        key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
        allocator: nil,
        valueOut: ptr
      )
    }
    if hwSt == noErr, let hwVal = hwRef?.takeRetainedValue() {
      usingHardware = CFBooleanGetValue(hwVal)
    } else {
      usingHardware = preferHardware
    }
    let dims = CMVideoFormatDescriptionGetDimensions(fmt)
    onLog(
      "info",
      "VideoToolbox ready mode=\(mode) hw=\(usingHardware) \(dims.width)x\(dims.height)"
    )
    session = s
    fmtDesc = fmt
    activeMode = mode
    waitingForKey = false
    return true
  }

  private func decodeVclNals(_ nals: [Data], label: String, allowJpegFallback: Bool) {
    guard let s = session, let fmt = fmtDesc else { return }
    let validNals = nals.filter { !$0.isEmpty }
    if validNals.isEmpty { return }
    var totalLen = 0
    for n in validNals { totalLen += 4 + n.count }
    if totalLen <= 4 { return }

    var avcc = Data(capacity: totalLen)
    for n in validNals {
      var lenBE = UInt32(n.count).bigEndian
      withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
      avcc.append(n)
    }

    var blockBuf: CMBlockBuffer?
    let bStatus = CMBlockBufferCreateWithMemoryBlock(
      allocator: nil,
      memoryBlock: nil,
      blockLength: avcc.count,
      blockAllocator: nil,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: avcc.count,
      flags: kCMBlockBufferAssureMemoryNowFlag,
      blockBufferOut: &blockBuf
    )
    guard bStatus == kCMBlockBufferNoErr, let bb = blockBuf else { return }
    let rStatus = avcc.withUnsafeBytes { rawPtr -> OSStatus in
      guard let baseAddr = rawPtr.baseAddress else { return kCMBlockBufferBadOffsetParameterErr }
      return CMBlockBufferReplaceDataBytes(
        with: baseAddr,
        blockBuffer: bb,
        offsetIntoDestination: 0,
        dataLength: avcc.count
      )
    }
    guard rStatus == kCMBlockBufferNoErr else { return }

    var sampleBuf: CMSampleBuffer?
    var sampleSize = avcc.count
    let sStatus = CMSampleBufferCreateReady(
      allocator: nil,
      dataBuffer: bb,
      formatDescription: fmt,
      sampleCount: 1,
      sampleTimingEntryCount: 0,
      sampleTimingArray: nil,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &sampleSize,
      sampleBufferOut: &sampleBuf
    )
    guard sStatus == noErr, let sb = sampleBuf else { return }

    var infoFlags = VTDecodeInfoFlags()
    let dStatus = VTDecompressionSessionDecodeFrame(
      s,
      sampleBuffer: sb,
      flags: [],
      infoFlagsOut: &infoFlags
    ) { [weak self] status, _, imageBuffer, _, _ in
      guard let self else { return }
      if status == noErr, let pb = imageBuffer {
        self.queue.async { [weak self] in
          self?.h264ConsecutiveErrors = 0
          self?.totalDecodedFrames += 1
        }
        self.publishPixelBuffer(pb, label: label)
      } else if status != noErr && allowJpegFallback {
        self.queue.async { [weak self] in
          self?.recordH264Failure(reason: "async VT decode OSStatus=\(status)")
        }
      }
    }
    if dStatus != noErr {
      if allowJpegFallback {
        recordH264Failure(reason: "sync VT decode OSStatus=\(dStatus)")
      } else {
        waitingForKey = true
        throttledKeyframeRequest()
      }
    } else {
      waitingForKey = false
    }
  }

  private func decodeJpeg(_ data: Data) {
    guard
      let src = CGImageSourceCreateWithData(data as CFData, nil),
      let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else {
      return
    }
    let w = cgImg.width
    let h = cgImg.height
    if w < 2 || h < 2 { return }
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    ]
    let status = CVPixelBufferCreate(
      nil,
      w,
      h,
      kCVPixelFormatType_32BGRA,
      attrs as CFDictionary,
      &pb
    )
    guard status == kCVReturnSuccess, let pixelBuffer = pb else { return }
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
      let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
      let colorSpace = CGColorSpaceCreateDeviceRGB()
      let bitmapInfo =
        CGBitmapInfo.byteOrder32Little.rawValue
        | CGImageAlphaInfo.premultipliedFirst.rawValue
      if let ctx = CGContext(
        data: base,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      ) {
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
      }
    }
    publishPixelBuffer(pixelBuffer, label: "JPEG")
  }
}

private final class QlinkMacRemoteSession {
  var nativeHandle: UInt64 = 0
  let textureId: Int64
  let texture: QlinkMacVideoTexture
  let decoder: QlinkMacHardwareDecoder
  weak var plugin: QlinkMacRemotePlugin?
  let readyLock = NSLock()
  var isReady = false
  var pendingActions: [() -> Void] = []

  init(
    textureId: Int64,
    texture: QlinkMacVideoTexture,
    decoder: QlinkMacHardwareDecoder,
    plugin: QlinkMacRemotePlugin
  ) {
    self.textureId = textureId
    self.texture = texture
    self.decoder = decoder
    self.plugin = plugin
  }

  func markReady(handle: UInt64) {
    readyLock.lock()
    nativeHandle = handle
    isReady = true
    let queued = pendingActions
    pendingActions.removeAll()
    readyLock.unlock()
    for act in queued {
      act()
    }
  }

  func runOrQueue(_ block: @escaping () -> Void) {
    readyLock.lock()
    if isReady {
      readyLock.unlock()
      block()
    } else {
      pendingActions.append(block)
      readyLock.unlock()
    }
  }
}

private final class WeakMacSessionBox {
  weak var session: QlinkMacRemoteSession?
}

private final class QlinkMacRemotePlugin: NSObject, FlutterStreamHandler {
  private let registrar: any FlutterPluginRegistrar
  private var textures: FlutterTextureRegistry { registrar.textures }
  private var eventSink: FlutterEventSink?
  private var sessions: [UInt64: QlinkMacRemoteSession] = [:]
  private var closeObserver: NSObjectProtocol?
  private let sessionLock = NSLock()

  init(controller: FlutterViewController) {
    let reg = controller.registrar(forPlugin: "QlinkMacRemotePlugin")
    self.registrar = reg
    super.init()

    let messenger = reg.messenger
    let methodCh = FlutterMethodChannel(
      name: "qlink/desktop_remote",
      binaryMessenger: messenger
    )
    let eventCh = FlutterEventChannel(
      name: "qlink/desktop_remote_events",
      binaryMessenger: messenger
    )
    eventCh.setStreamHandler(self)

    methodCh.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call: call, result: result)
    }

    if let win = controller.view.window {
      observeWindowClose(win)
    } else {
      DispatchQueue.main.async { [weak self, weak controller] in
        if let win = controller?.view.window {
          self?.observeWindowClose(win)
        }
      }
    }
  }

  deinit {
    if let obs = closeObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    stopAllSessions()
  }

  private func observeWindowClose(_ window: NSWindow) {
    guard closeObserver == nil else { return }
    closeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: window,
      queue: .main
    ) { [weak self] _ in
      self?.stopAllSessions()
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  func emitEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(payload)
    }
  }

  private func stopAllSessions() {
    sessionLock.lock()
    let all = Array(sessions.values)
    sessions.removeAll()
    sessionLock.unlock()

    for sess in all {
      if sess.nativeHandle != 0 {
        QlinkFfiBridgeApi.shared?.stopSession(sess.nativeHandle)
      }
      sess.decoder.releaseDecoder()
      let tid = sess.textureId
      let texRegistry = registrar.textures
      DispatchQueue.main.async {
        texRegistry.unregisterTexture(tid)
      }
    }
  }

  private func cleanupSession(_ handle: UInt64) {
    sessionLock.lock()
    let sess = sessions.removeValue(forKey: handle)
    sessionLock.unlock()
    if let sess {
      sess.decoder.releaseDecoder()
      let tid = sess.textureId
      let texRegistry = registrar.textures
      DispatchQueue.main.async {
        texRegistry.unregisterTexture(tid)
      }
    }
  }

  private func handleMethodCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "startRemoteControl":
      guard let configJson = args?["configJson"] as? String, !configJson.isEmpty else {
        result(FlutterError(code: "INVALID_ARGS", message: "missing configJson", details: nil))
        return
      }
      guard let ffi = QlinkFfiBridgeApi.shared else {
        result(
          FlutterError(
            code: "FFI_MISSING",
            message: "Unable to load libqlink_ffi.dylib (please run cargo build --workspace --release)",
            details: nil
          )
        )
        return
      }
      let tex = QlinkMacVideoTexture()
      let texReg = registrar.textures
      let tid = texReg.register(tex)
      let box = WeakMacSessionBox()
      let dec = QlinkMacHardwareDecoder(
        texture: tex,
        registry: texReg,
        textureId: tid,
        onSize: { [weak self] w, h, lbl in
          guard let holder = box.session else { return }
          holder.runOrQueue { [weak self, weak holder] in
            guard let s = holder else { return }
            self?.emitEvent([
              "type": "video_size",
              "handle": s.nativeHandle,
              "width": w,
              "height": h,
              "codecLabel": lbl,
            ])
          }
        },
        onRequestKeyframe: {
          guard let holder = box.session else { return }
          holder.runOrQueue { [weak holder] in
            guard let s = holder, s.nativeHandle != 0 else { return }
            QlinkFfiBridgeApi.shared?.requestKeyframe(s.nativeHandle)
          }
        },
        onCodecFallback: { codec in
          guard let holder = box.session else { return }
          holder.runOrQueue { [weak holder] in
            guard let s = holder, s.nativeHandle != 0 else { return }
            let json = "{\"codec\":\"\(codec)\"}"
            json.withCString { cStr in
              QlinkFfiBridgeApi.shared?.sendPolicyJson(s.nativeHandle, cStr)
            }
          }
        },
        onLog: { [weak self] level, msg in
          guard let holder = box.session else { return }
          holder.runOrQueue { [weak self, weak holder] in
            guard let s = holder else { return }
            self?.emitEvent([
              "type": "log",
              "handle": s.nativeHandle,
              "level": level,
              "message": msg,
            ])
          }
        },
        onError: { [weak self] msg in
          guard let holder = box.session else { return }
          holder.runOrQueue { [weak self, weak holder] in
            guard let s = holder else { return }
            self?.emitEvent([
              "type": "error",
              "handle": s.nativeHandle,
              "message": msg,
            ])
          }
        }
      )
      let sessionObj = QlinkMacRemoteSession(
        textureId: tid,
        texture: tex,
        decoder: dec,
        plugin: self
      )
      box.session = sessionObj
      let ud = Unmanaged.passRetained(sessionObj).toOpaque()

      let onConn: QlinkFfiBridgeApi.CStrCb = { rawUd, cStr in
        guard let rawUd else { return }
        let s = Unmanaged<QlinkMacRemoteSession>.fromOpaque(rawUd).takeUnretainedValue()
        let msg = cStr.map { String(cString: $0) } ?? ""
        s.runOrQueue {
          s.plugin?.emitEvent([
            "type": "connected",
            "handle": s.nativeHandle,
            "payload": msg,
          ])
        }
      }
      let onFrame: QlinkFfiBridgeApi.VideoCb = { rawUd, kind, w, h, _, dataPtr, len in
        guard let rawUd, let dataPtr, len > 0 else { return }
        let s = Unmanaged<QlinkMacRemoteSession>.fromOpaque(rawUd).takeUnretainedValue()
        let copied = Data(bytes: dataPtr, count: len)
        s.decoder.submitFrame(kind: kind, width: Int(w), height: Int(h), payload: copied)
      }
      let onTel: QlinkFfiBridgeApi.CStrCb = { rawUd, cStr in
        guard let rawUd else { return }
        let s = Unmanaged<QlinkMacRemoteSession>.fromOpaque(rawUd).takeUnretainedValue()
        let msg = cStr.map { String(cString: $0) } ?? ""
        s.runOrQueue {
          s.plugin?.emitEvent([
            "type": "telemetry",
            "handle": s.nativeHandle,
            "payload": msg,
          ])
        }
      }
      let onErr: QlinkFfiBridgeApi.CStrCb = { rawUd, cStr in
        guard let rawUd else { return }
        let s = Unmanaged<QlinkMacRemoteSession>.fromOpaque(rawUd).takeUnretainedValue()
        let msg = cStr.map { String(cString: $0) } ?? ""
        s.runOrQueue {
          s.plugin?.emitEvent([
            "type": "error",
            "handle": s.nativeHandle,
            "message": msg,
          ])
        }
      }
      let onClosed: QlinkFfiBridgeApi.CStrCb = { rawUd, cStr in
        guard let rawUd else { return }
        let s = Unmanaged<QlinkMacRemoteSession>.fromOpaque(rawUd).takeRetainedValue()
        let msg = cStr.map { String(cString: $0) } ?? ""
        s.runOrQueue {
          let h = s.nativeHandle
          s.plugin?.emitEvent([
            "type": "closed",
            "handle": h,
            "reason": msg,
          ])
          s.plugin?.cleanupSession(h)
          s.decoder.releaseDecoder()
          // Defer final release of `s` to the main queue so it cannot race with
          // main-thread texture unregistration or window teardown.
          DispatchQueue.main.async {
            withExtendedLifetime(s) {}
          }
        }
      }

      let handle = configJson.withCString { cCfg in
        ffi.startRaw(cCfg, ud, onConn, onFrame, onTel, onErr, onClosed)
      }
      if handle == 0 {
        Unmanaged<QlinkMacRemoteSession>.fromOpaque(ud).release()
        dec.releaseDecoder()
        texReg.unregisterTexture(tid)
        result(
          FlutterError(code: "START_FAILED", message: "Invalid session configuration", details: nil)
        )
        return
      }
      sessionLock.lock()
      sessions[handle] = sessionObj
      sessionLock.unlock()
      sessionObj.markReady(handle: handle)
      result([
        "handle": handle,
        "textureId": tid,
      ])

    case "stopRemoteControl":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      if handle != 0 {
        QlinkFfiBridgeApi.shared?.stopSession(handle)
        cleanupSession(handle)
      }
      result(nil)

    case "sendMouseMove":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      let x = (args?["x"] as? NSNumber)?.int32Value ?? 0
      let y = (args?["y"] as? NSNumber)?.int32Value ?? 0
      let rel = (args?["relative"] as? NSNumber)?.boolValue ?? true
      if handle != 0 {
        QlinkFfiBridgeApi.shared?.sendMouseMove(handle, x, y, rel)
      }
      result(nil)

    case "sendInput":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      let json = (args?["json"] as? String) ?? ""
      if handle != 0 && !json.isEmpty {
        json.withCString { cStr in
          QlinkFfiBridgeApi.shared?.sendInputJson(handle, cStr)
        }
      }
      result(nil)

    case "sendPolicy":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      let json = (args?["json"] as? String) ?? ""
      if handle != 0 && !json.isEmpty {
        if json.contains("\"codec\"") {
          sessionLock.lock()
          let sess = sessions[handle]
          sessionLock.unlock()
          sess?.decoder.resetCodecFallback()
        }
        json.withCString { cStr in
          QlinkFfiBridgeApi.shared?.sendPolicyJson(handle, cStr)
        }
      }
      result(nil)

    case "setDecoderMode":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      let mode = (args?["mode"] as? String) ?? "auto"
      if handle != 0 {
        sessionLock.lock()
        let sess = sessions[handle]
        sessionLock.unlock()
        sess?.decoder.setDecoderMode(mode)
      }
      result(nil)

    case "requestKeyframe":
      let handle = (args?["handle"] as? NSNumber)?.uint64Value ?? 0
      if handle != 0 {
        QlinkFfiBridgeApi.shared?.requestKeyframe(handle)
      }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

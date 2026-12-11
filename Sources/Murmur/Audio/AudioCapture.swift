@preconcurrency import AVFoundation
import Accelerate
import CoreAudio
import os

struct AudioInputDevice: Identifiable, Hashable, Sendable {
  let id: String  // CoreAudio Device UID
  let deviceID: AudioDeviceID
  let name: String
  let isDefault: Bool
}

enum AudioDeviceManager {
  static func defaultInputDeviceID() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
  }

  static func inputDevices() -> [AudioInputDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard
      AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
      size > 0
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    guard count > 0, Int(size).isMultiple(of: MemoryLayout<AudioDeviceID>.size) else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
    else { return [] }

    let defaultID = defaultInputDeviceID()
    var result: [AudioInputDevice] = []
    for id in ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size) {
      guard hasInputStreams(id),
        let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
        let name = stringProperty(id, selector: kAudioObjectPropertyName)
      else { continue }
      result.append(
        AudioInputDevice(id: uid, deviceID: id, name: name, isDefault: id == defaultID))
    }
    return result.sorted { lhs, rhs in
      if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
      return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
  }

  /// Resolves a configured `audio.input_device` string by either CoreAudio UID or case-insensitive name.
  static func deviceID(matching query: String?) -> AudioDeviceID? {
    guard let raw = query?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty,
      raw.caseInsensitiveCompare("default") != .orderedSame
    else { return nil }
    let devices = inputDevices()
    if let exactUID = devices.first(where: { $0.id == raw }) {
      return exactUID.deviceID
    }
    if let exactName = devices.first(where: {
      $0.name.localizedCaseInsensitiveCompare(raw) == .orderedSame
    }) {
      return exactName.deviceID
    }
    return devices.first(where: { $0.name.localizedCaseInsensitiveContains(raw) })?.deviceID
  }

  private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
    return status == noErr && size > 0
  }

  private static func stringProperty(
    _ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector
  ) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var cfString: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfString)
    guard status == noErr, let str = cfString?.takeRetainedValue() else { return nil }
    return str as String
  }
}

/// Lock-protected sink router decoupling CoreAudio tap delivery from a fixed transcriber pointer
/// so 55 s Gemini rotation can atomically switch targets without dropping or misrouting frames (Gate 3).
final class AudioStreamRouter: Sendable {
  private struct State: @unchecked Sendable {
    var sink: (any AudioIngressSink)?
    var sessionID: UInt64 = 0
  }

  private let lock = OSAllocatedUnfairLock(initialState: State())

  init(sink: (any AudioIngressSink)? = nil, sessionID: UInt64 = 0) {
    lock.withLock { s in
      s.sink = sink
      s.sessionID = sessionID
    }
  }

  func currentSink() -> (any AudioIngressSink)? {
    lock.withLock { $0.sink }
  }

  func switchSink(to newSink: (any AudioIngressSink)?, sessionID: UInt64) {
    lock.withLock { s in
      s.sink = newSink
      s.sessionID = sessionID
    }
  }

  /// Atomically switches from the current sink to `newSink` under `lock`, sealing the previous
  /// sink iff it has admitted audio or pending commands (preventing any in-flight tap callback
  /// from racing with `oldClient.finish()` during 55 s Gemini rotation, Gate 3).
  @discardableResult
  func switchSinkAndSealPreviousIfTouched(
    to newSink: (any AudioIngressSink)?,
    sessionID: UInt64,
    previousSealID: UInt64 = 0
  ) -> Bool {
    lock.withLock { s in
      let oldSink = s.sink
      var sealedOld = false
      if let oldSink, !oldSink.isUntouchedEmptyFromProducer {
        oldSink.enqueueSealFromProducer(sealID: previousSealID)
        sealedOld = true
      }
      s.sink = newSink
      s.sessionID = sessionID
      return sealedOld
    }
  }

  /// Atomically extracts un-attempted pending commands (preserving multi-cycle `audio` + `seal`
  /// boundaries and open cycle state) from `oldSink`, imports them verbatim into `newSink`, and
  /// switches the router to `newSink` under `lock` (Gates 4 & 6).
  @discardableResult
  func atomicallyTransferAndSwitch(
    from oldSink: any AudioIngressSink,
    to newSink: any AudioIngressSink,
    sessionID: UInt64,
    sealIfNoPendingDrain: Bool,
    fallbackSealID: UInt64 = 0
  ) -> Bool {
    lock.withLock { s in
      guard let transfer = oldSink.extractUnattemptedPendingFromProducer() else { return false }
      guard
        newSink.importUnattemptedTransferFromProducer(
          transfer, forceSealIfOpen: sealIfNoPendingDrain, fallbackSealID: fallbackSealID)
      else { return false }
      s.sink = newSink
      s.sessionID = sessionID
      return true
    }
  }

  @discardableResult
  func submitAudio(_ data: Data) -> Bool {
    lock.withLock { s in
      guard let sink = s.sink else { return false }
      return sink.enqueueAudioFromProducer(data)
    }
  }

  func sealCurrentSink(sealID: UInt64 = 0) {
    lock.withLock { s in
      s.sink?.enqueueSealFromProducer(sealID: sealID)
    }
  }

  /// Advances the active sink's OpenAI commit cycle under `lock` so deferred `controlQueue`
  /// resumes automatically follow any pre-send failover that switched `s.sink` (Gates 3 & 6).
  func resumeCurrentSink() {
    lock.withLock { s in
      s.sink?.resumeAudioFromProducer()
    }
  }
}

/// Reusable single-use supply carrier for `AVAudioConverter.convert` without per-tap heap allocs.
private final class ReusableBufferSupply: @unchecked Sendable {
  private var buffer: AVAudioPCMBuffer?

  func load(_ buffer: AVAudioPCMBuffer) {
    self.buffer = buffer
  }

  func take() -> AVAudioPCMBuffer? {
    defer { buffer = nil }
    return buffer
  }
}

/// Dedicated serial converter helper keeping tap-time conversion & end-of-stream residual drain
/// cleanly reusable and deterministically unit-testable (Gates 3 & 4).
final class PCMResampler: @unchecked Sendable {
  enum ConvertResult: Sendable, Equatable {
    case pcm(Data)
    case priming
    case failure(String)
  }

  static let maxScratchFrames: AVAudioFrameCount = 192_000

  let inputFormat: AVAudioFormat
  let outputFormat: AVAudioFormat
  let converter: AVAudioConverter
  private var scratch: AVAudioPCMBuffer
  private let supply = ReusableBufferSupply()
  private let lock = OSAllocatedUnfairLock()

  init?(from inputFormat: AVAudioFormat, targetSampleRate: Double) {
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
      ),
      let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
      let initialScratch = AVAudioPCMBuffer(
        pcmFormat: outputFormat,
        frameCapacity: max(1024, AVAudioFrameCount(ceil(targetSampleRate * 0.12)))
      )
    else { return nil }
    self.inputFormat = inputFormat
    self.outputFormat = outputFormat
    self.converter = converter
    self.scratch = initialScratch
  }

  /// Distinguishes valid PCM output, normal priming (0 frames available yet), and terminal
  /// conversion errors (overflow / allocation / AVAudioConverter error) so frames are never
  /// silently dropped (Gate 3).
  func convertResult(_ input: AVAudioPCMBuffer) -> ConvertResult {
    lock.lock()
    defer { lock.unlock() }

    guard input.frameLength > 0 else { return .priming }
    let needed =
      AVAudioFrameCount(ceil(Double(input.frameLength) * outputFormat.sampleRate / inputFormat.sampleRate))
      + 16
    guard needed <= Self.maxScratchFrames else {
      return .failure("音频缓冲帧数超限")
    }
    if scratch.frameCapacity < needed {
      guard let grown = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: needed) else {
        return .failure("音频重采样缓冲分配失败")
      }
      scratch = grown
    }
    scratch.frameLength = 0
    supply.load(input)

    var error: NSError?
    let status = converter.convert(to: scratch, error: &error) { _, inputStatus in
      if let next = self.supply.take() {
        inputStatus.pointee = .haveData
        return next
      }
      inputStatus.pointee = .noDataNow
      return nil
    }
    if error != nil || status == .error {
      return .failure("音频重采样失败")
    }
    guard let pcm = scratch.int16ChannelData?[0], scratch.frameLength > 0 else {
      return .priming
    }
    return .pcm(Data(bytes: pcm, count: Int(scratch.frameLength) * 2))
  }

  /// Convenience wrapper returning owned PCM bytes when available.
  func convert(_ input: AVAudioPCMBuffer) -> Data? {
    if case .pcm(let data) = convertResult(input) { return data }
    return nil
  }

  /// Loop-drains any remaining converter priming/buffered samples on `.endOfStream` into owned
  /// Int16 PCM chunks, surfacing any terminal converter error explicitly (Gate 3).
  func drainEndOfStreamResult() -> (chunks: [Data], error: String?) {
    lock.lock()
    defer { lock.unlock() }

    var chunks: [Data] = []
    for _ in 0..<16 {
      scratch.frameLength = 0
      var error: NSError?
      let status = converter.convert(to: scratch, error: &error) { _, inputStatus in
        inputStatus.pointee = .endOfStream
        return nil
      }
      if error != nil || status == .error {
        return (chunks, "音频尾帧排空失败")
      }
      if let pcm = scratch.int16ChannelData?[0], scratch.frameLength > 0 {
        chunks.append(Data(bytes: pcm, count: Int(scratch.frameLength) * 2))
      }
      if status == .endOfStream || scratch.frameLength == 0 {
        break
      }
    }
    return (chunks, nil)
  }

  func drainEndOfStream() -> [Data] {
    drainEndOfStreamResult().chunks
  }
}

final class AudioCapture: @unchecked Sendable {
  /// Serial control queue ensuring hardware start, seal-and-stop, converter drain, and sequential
  /// session handoffs never overlap on CoreAudio hardware (Gate 3).
  static let controlQueue = DispatchQueue(label: "com.murmur.audio.control", qos: .userInteractive)

  private static let nextCaptureID = OSAllocatedUnfairLock<UInt64>(initialState: 0)

  let captureID: UInt64
  let engine = AVAudioEngine()
  let router: AudioStreamRouter

  private struct RouteState: @unchecked Sendable {
    var isStarting = false
    var startedOnce = false
    var tapped = false
    var running = false
    var sealRequested = false
    var sealing = false
    var discarding = false
    var errorReported = false
    var terminalError: String?
    var lastVoiceDate: Date?
    var tapFormat: AVAudioFormat?
    var assignedDevice: AudioDeviceID?
    var resampler: PCMResampler?
  }

  private let routeLock = OSAllocatedUnfairLock(initialState: RouteState())
  private let callbacks = DispatchGroup()

  init(router: AudioStreamRouter = AudioStreamRouter()) {
    self.captureID = Self.nextCaptureID.withLock { id in
      id &+= 1
      return id
    }
    self.router = router
  }

  /// True when this capture was started via `startAsync` (in flight or running) so configuration
  /// change verification should serialize on `AudioCapture.controlQueue` instead of racing startup.
  var shouldVerifyRouteOnControlQueue: Bool {
    routeLock.withLock { $0.isStarting || $0.startedOnce }
  }

  /// Thread-safe route integrity check protected by `routeLock` (Gate 3).
  func routeIsIntact(devices: [AudioInputDevice]) -> Bool {
    let currentFormat = engine.inputNode.outputFormat(forBus: 0)
    let isEngineRunning = engine.isRunning
    return routeLock.withLock { s in
      guard s.tapped && s.running && isEngineRunning, let tapFormat = s.tapFormat,
        s.assignedDevice.map({ id in devices.contains { $0.deviceID == id } }) ?? true
      else { return false }
      return tapFormat == currentFormat
    }
  }

  /// Serializes `.AVAudioEngineConfigurationChange` verification onto `AudioCapture.controlQueue`
  /// AFTER any in-flight `startAsync` completes, eliminating false disconnects during device-switch
  /// startup while remaining fenced by `captureID` (Gate 3).
  func verifyRouteIntactAsync(completion: @escaping @Sendable (UInt64, Bool) -> Void) {
    let id = captureID
    Self.controlQueue.async { [self] in
      let skipCheck = routeLock.withLock { s -> Bool in
        s.discarding || s.sealing || s.sealRequested || (!s.tapped && !s.running)
      }
      if skipCheck {
        completion(id, true)
        return
      }
      let intact = routeIsIntact(devices: AudioDeviceManager.inputDevices())
      completion(id, intact)
    }
  }

  /// Synchronous start (preserved for direct callers); prefer `startAsync` on hot paths so
  /// MainActor & CGEventTap are never blocked by CoreAudio hardware initialization.
  func start(
    sampleRate: Double,
    deviceQuery: String? = nil,
    voiceThreshold: Double = 0.012,
    onTapEntry: (@Sendable (Int) -> Void)? = nil,
    onLevel: (@Sendable (Double, Int) -> Void)? = nil,
    onFrame: (@Sendable (Data, Double) -> Void)? = nil,
    onCaptureError: (@Sendable (UInt64, String) -> Void)? = nil
  ) throws {
    let alreadyActive = routeLock.withLock { $0.tapped || $0.discarding || $0.sealing }
    guard !alreadyActive else { throw MurmurError("麦克风正在采集") }

    let inputNode = engine.inputNode
    var selectedDevice: AudioDeviceID?
    if let deviceID = AudioDeviceManager.deviceID(matching: deviceQuery) {
      guard let audioUnit = inputNode.audioUnit else { throw MurmurError("无法切换到所选麦克风") }
      var targetID = deviceID
      let status = AudioUnitSetProperty(
        audioUnit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &targetID,
        UInt32(MemoryLayout<AudioDeviceID>.size)
      )
      if status != noErr, AudioDeviceManager.deviceID(matching: deviceQuery) != nil {
        throw MurmurError("无法切换到所选麦克风")
      }
      if status == noErr { selectedDevice = deviceID }
    }

    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
      throw MurmurError("麦克风不可用")
    }

    guard let resampler = PCMResampler(from: inputFormat, targetSampleRate: sampleRate) else {
      throw MurmurError("音频重采样初始化失败")
    }

    // Request low-latency ~20ms tap chunks (CoreAudio may still deliver its preferred buffer length).
    let bufferSize = AVAudioFrameCount(max(512, inputFormat.sampleRate * 0.02))
    let callbacks = self.callbacks
    let routeLock = self.routeLock
    let router = self.router
    let cid = self.captureID

    inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { buffer, _ in
      // Enter callbacks group before checking sealing/discarding so sealAndStop waits for every
      // already-entered callback to finish converting and submitting before EOS (Gate 3).
      callbacks.enter()
      defer { callbacks.leave() }

      let active = routeLock.withLock { !$0.sealing && !$0.discarding }
      guard active else { return }

      let frameLength = Int(buffer.frameLength)
      onTapEntry?(frameLength)

      let rms = Self.extractFloatRMS(from: buffer)
      if rms > voiceThreshold {
        let now = Date()
        routeLock.withLock { $0.lastVoiceDate = now }
      }

      switch resampler.convertResult(buffer) {
      case .pcm(let data):
        if let onFrame {
          onFrame(data, rms)
        } else {
          _ = router.submitAudio(data)
          onLevel?(rms, frameLength)
        }
      case .priming:
        if onFrame == nil {
          onLevel?(rms, frameLength)
        }
      case .failure(let reason):
        let shouldReport = routeLock.withLock { s -> Bool in
          if s.terminalError == nil { s.terminalError = reason }
          guard !s.errorReported, !s.discarding else { return false }
          s.errorReported = true
          return true
        }
        if shouldReport {
          onCaptureError?(cid, reason)
        }
      }
    }

    let finalSelectedDevice = selectedDevice
    routeLock.withLock { s in
      s.tapped = true
      s.tapFormat = inputFormat
      s.assignedDevice = finalSelectedDevice
      s.resampler = resampler
    }

    do {
      try engine.start()
      routeLock.withLock { s in
        s.running = true
        s.startedOnce = true
      }
    } catch {
      stopNow(discard: true)
      throw error
    }
  }

  /// Starts capture asynchronously on `AudioCapture.controlQueue`, checking `shouldProceed` before
  /// touching CoreAudio so a cancelled/superseded generation never opens the microphone (Gate 3).
  func startAsync(
    sampleRate: Double,
    deviceQuery: String? = nil,
    voiceThreshold: Double = 0.012,
    shouldProceed: @escaping @Sendable () -> Bool,
    onTapEntry: (@Sendable (Int) -> Void)? = nil,
    onLevel: @escaping @Sendable (Double, Int) -> Void,
    onCaptureError: (@Sendable (UInt64, String) -> Void)? = nil,
    completion: @escaping @Sendable (Result<Void, Error>) -> Void
  ) {
    routeLock.withLock { $0.isStarting = true }
    Self.controlQueue.async { [self] in
      defer { routeLock.withLock { $0.isStarting = false } }
      let blocked = routeLock.withLock { $0.discarding || $0.sealing || $0.sealRequested }
      guard !blocked, shouldProceed() else {
        completion(.success(()))
        return
      }
      do {
        try start(
          sampleRate: sampleRate,
          deviceQuery: deviceQuery,
          voiceThreshold: voiceThreshold,
          onTapEntry: onTapEntry,
          onLevel: onLevel,
          onCaptureError: onCaptureError
        )
        if routeLock.withLock({ $0.discarding }) {
          stopNow(discard: true)
        }
        completion(.success(()))
      } catch {
        completion(.failure(error))
      }
    }
  }

  /// Lossless seal-then-EOS shutdown on `AudioCapture.controlQueue` (Gate 3):
  /// 1. Marks `sealRequested` so a not-yet-started `startAsync` will skip opening hardware, while
  ///    continuing to admit tap callbacks right up until `controlQueue` stops the hardware I/O.
  /// 2. On `controlQueue`: stops CoreAudio I/O (`engine.stop()` + `removeTap` + `callbacks.wait()`),
  ///    allowing every already-entered tap callback to finish submitting and recording voice time.
  /// 3. Loop-drains residual `AVAudioConverter` priming samples into the SAME outbound sink.
  /// 4. Enqueues `.seal` strictly AFTER the last residual chunk into the SAME FIFO.
  func sealAndStopAsync(
    sealID: UInt64 = 0,
    onAudioIOStopped: (@Sendable (Date?) -> Void)? = nil,
    onDrainError: (@Sendable (UInt64, String) -> Void)? = nil,
    onSealed: (@Sendable (UInt64, String?) -> Void)? = nil
  ) {
    routeLock.withLock { s in
      s.sealRequested = true
    }

    let cid = captureID
    Self.controlQueue.async { [self] in
      routeLock.withLock { s in
        s.sealing = true
      }
      let (wasTapped, shouldDiscard, resampler, finalLastVoice) = stopHardwareOnControlQueue()
      onAudioIOStopped?(finalLastVoice)

      var finalError: String? = routeLock.withLock { $0.discarding ? nil : $0.terminalError }
      if !shouldDiscard {
        if wasTapped, let resampler {
          let drained = resampler.drainEndOfStreamResult()
          for residual in drained.chunks where !residual.isEmpty {
            _ = router.submitAudio(residual)
          }
          if let drainErr = drained.error {
            let shouldReport = routeLock.withLock { s -> Bool in
              if s.terminalError == nil { s.terminalError = drainErr }
              guard !s.errorReported, !s.discarding else { return false }
              s.errorReported = true
              return true
            }
            if finalError == nil { finalError = drainErr }
            if shouldReport {
              onDrainError?(cid, drainErr)
            }
          }
        }
        router.sealCurrentSink(sealID: sealID)
      }
      onSealed?(cid, shouldDiscard ? nil : finalError)
    }
  }

  /// Immediate discard stop for explicit user cancel / teardown (never drains or sends EOS).
  func cancelAndStopAsync() {
    routeLock.withLock { s in
      s.discarding = true
      s.sealRequested = true
      s.sealing = true
    }
    Self.controlQueue.async { [self] in
      _ = stopHardwareOnControlQueue()
    }
  }

  /// Synchronous stop (preserved for legacy/direct test callers).
  func stop() {
    stopNow(discard: true)
  }

  private func stopNow(discard: Bool) {
    routeLock.withLock { s in
      s.sealing = true
      if discard { s.discarding = true }
    }
    _ = stopHardwareOnControlQueue()
  }

  private func stopHardwareOnControlQueue() -> (
    wasTapped: Bool, shouldDiscard: Bool, resampler: PCMResampler?, lastVoiceDate: Date?
  ) {
    engine.stop()
    let info = routeLock.withLock { s -> (Bool, Bool, PCMResampler?) in
      let wasTapped = s.tapped
      let discard = s.discarding
      let resampler = s.resampler
      s.running = false
      s.tapped = false
      s.tapFormat = nil
      s.assignedDevice = nil
      s.resampler = nil
      return (wasTapped, discard, resampler)
    }
    if info.0 {
      engine.inputNode.removeTap(onBus: 0)
      callbacks.wait()
    }
    let finalVoice = routeLock.withLock { $0.lastVoiceDate }
    return (info.0, info.1, info.2, finalVoice)
  }

  /// NEON SIMD vectorized channel-0 RMS via Accelerate `vDSP_rmsqv` (exact mathematical parity with
  /// scalar sqrt(sum(x^2)/N) while ~15-30x faster).
  static func extractFloatRMS(from buffer: AVAudioPCMBuffer) -> Double {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
    var rms: Float = 0
    vDSP_rmsqv(channel, 1, &rms, vDSP_Length(buffer.frameLength))
    return Double(rms)
  }
}

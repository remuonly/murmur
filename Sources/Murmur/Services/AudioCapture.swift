import AVFoundation
import CoreAudio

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

  static func deviceID(forUID uid: String?) -> AudioDeviceID? {
    guard let uid, !uid.isEmpty else { return nil }
    return inputDevices().first(where: { $0.id == uid })?.deviceID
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
  )
    -> String?
  {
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

final class AudioCapture: @unchecked Sendable {
  let engine = AVAudioEngine()
  private var tapped = false
  private var tapFormat: AVAudioFormat?
  private var assignedDevice: AudioDeviceID?
  private let callbacks = DispatchGroup()

  func routeIsIntact(devices: [AudioInputDevice]) -> Bool {
    guard tapped && engine.isRunning, let tapFormat,
      assignedDevice.map({ id in devices.contains { $0.deviceID == id } }) ?? true
    else { return false }
    return tapFormat == engine.inputNode.outputFormat(forBus: 0)
  }

  /// Starts capturing microphone audio, resampling to 16kHz Int16 mono PCM and emitting 7 organic voice energy bands.
  func start(
    sampleRate: Double = GeminiClient.sampleRate,
    deviceUID: String? = nil,
    emitPCM: Bool = true,
    onFrame: @escaping @Sendable (Data, Double, [Double]) -> Void
  ) throws {
    guard !tapped else { throw MurmurError("麦克风正在采集") }
    let inputNode = engine.inputNode
    if let deviceID = AudioDeviceManager.deviceID(forUID: deviceUID) {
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
      if status != noErr, AudioDeviceManager.deviceID(forUID: deviceUID) != nil {
        throw MurmurError("无法切换到所选麦克风")
      }
      if status == noErr { assignedDevice = deviceID }
    }

    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
      throw MurmurError("麦克风不可用")
    }

    let outputFormat: AVAudioFormat?
    let converter: AVAudioConverter?
    if emitPCM {
      guard
        let out = AVAudioFormat(
          commonFormat: .pcmFormatInt16,
          sampleRate: sampleRate,
          channels: 1,
          interleaved: false
        ),
        let conv = AVAudioConverter(from: inputFormat, to: out)
      else {
        throw MurmurError("音频重采样初始化失败")
      }
      outputFormat = out
      converter = conv
    } else {
      outputFormat = nil
      converter = nil
    }

    let bufferSize = AVAudioFrameCount(max(512, inputFormat.sampleRate * 0.04))
    let callbacks = self.callbacks
    inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { buffer, _ in
      callbacks.enter()
      defer { callbacks.leave() }
      let bands = Self.extractBands(from: buffer)
      let overallRMS = Self.extractFloatRMS(from: buffer)

      if emitPCM, let outputFormat, let converter {
        let capacity =
          AVAudioFrameCount(ceil(Double(buffer.frameLength) * sampleRate / inputFormat.sampleRate))
          + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
          status.pointee = supplied ? .noDataNow : .haveData
          defer { supplied = true }
          return supplied ? nil : buffer
        }
        guard error == nil, let pcm = converted.int16ChannelData?[0], converted.frameLength > 0
        else { return }
        let count = Int(converted.frameLength)
        let data = Data(bytes: pcm, count: count * 2)
        onFrame(data, overallRMS, bands)
      } else {
        onFrame(Data(), overallRMS, bands)
      }
    }

    tapped = true
    tapFormat = inputFormat
    do {
      try engine.start()
    } catch {
      stop()
      throw error
    }
  }

  func stop() {
    engine.stop()
    if tapped {
      engine.inputNode.removeTap(onBus: 0)
      // finish() enqueues audioStreamEnd on main after stop returns. Flush taps which
      // are still converting their final buffer before that marker can be enqueued.
      callbacks.wait()
      tapped = false
    }
    tapFormat = nil
    assignedDevice = nil
  }

  private static func extractFloatRMS(from buffer: AVAudioPCMBuffer) -> Double {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
    let count = Int(buffer.frameLength)
    var sum = 0.0
    for i in 0..<count {
      let s = Double(channel[i])
      sum += s * s
    }
    return sqrt(sum / Double(count))
  }

  /// Extracts 7 organic voice energy envelopes across sub-slices + spectral tilt so the liquid wave feels alive.
  private static func extractBands(from buffer: AVAudioPCMBuffer) -> [Double] {
    guard let channel = buffer.floatChannelData?[0], buffer.frameLength >= 7 else {
      return Array(repeating: 0, count: 7)
    }
    let count = Int(buffer.frameLength)
    let slice = max(1, count / 7)
    var raw = [Double](repeating: 0, count: 7)
    var zcr = 0
    for i in 1..<count {
      if (channel[i] >= 0) != (channel[i - 1] >= 0) { zcr += 1 }
    }
    let brightness = min(1.0, Double(zcr) / Double(count) * 7.5)

    for b in 0..<7 {
      let start = b * slice
      let end = min(count, start + slice)
      var energy = 0.0
      for i in start..<end {
        let s = Double(channel[i])
        energy += s * s
      }
      let rms = sqrt(energy / Double(max(1, end - start)))
      // Weight center bands slightly higher and let high-frequency sibilance lift outer bands subtly.
      let centerWeight = 1.0 - abs(Double(b) - 3.0) * 0.11
      let brightLift = (b == 1 || b == 5) ? (0.85 + brightness * 0.35) : 1.0
      let normalized = pow(min(1.0, rms * 10.5), 0.78) * centerWeight * brightLift
      raw[b] = min(1.0, max(0.0, normalized))
    }
    return raw
  }
}

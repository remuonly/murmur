import AVFoundation
import Foundation

enum SoundCue: CaseIterable, Sendable {
  case start
  case lockHandsFree
  case stop
  case cancel
  case copied
  case error
}

/// All playback and lazy synthesis runs off `@MainActor` on a dedicated serial utility queue so
/// audio cue playback never blocks `finish()` or hotkey handling and zero WAVs are synthesized
/// when `sound_effects` is disabled.
private final class SoundPlaybackWorker: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.murmur.sound.worker", qos: .utility)
  private var players: [SoundCue: AVAudioPlayer] = [:]

  func play(_ cue: SoundCue) {
    queue.async { [self] in
      if let existing = players[cue] {
        existing.currentTime = 0
        existing.play()
        return
      }
      let data = SoundEffects.synthesize(cue)
      guard let player = try? AVAudioPlayer(data: data) else { return }
      player.prepareToPlay()
      players[cue] = player
      player.play()
    }
  }
}

@MainActor
final class SoundEffects {
  static let shared = SoundEffects()

  private let worker = SoundPlaybackWorker()

  private init() {}

  func play(_ cue: SoundCue, enabled: Bool) {
    guard enabled else { return }
    worker.play(cue)
  }

  nonisolated static func synthesize(_ cue: SoundCue) -> Data {
    let sr = 44_100.0
    let samples: [Float]
    switch cue {
    case .start:
      samples = tactileTap(
        duration: 0.052, sampleRate: sr, freq: 523.25, overtone: 1.5, gain: 0.080)
    case .lockHandsFree:
      let first = tactileTap(
        duration: 0.045, sampleRate: sr, freq: 523.25, overtone: 2.0, gain: 0.072)
      let gap = [Float](repeating: 0, count: Int(sr * 0.020))
      let second = tactileTap(
        duration: 0.064, sampleRate: sr, freq: 783.99, overtone: 2.0, gain: 0.072)
      samples = first + gap + second
    case .stop:
      samples = tactileTap(
        duration: 0.046, sampleRate: sr, freq: 349.23, overtone: 1.5, gain: 0.075)
    case .cancel:
      samples = tactileTap(
        duration: 0.050, sampleRate: sr, freq: 261.63, overtone: 1.25, gain: 0.068)
    case .copied:
      samples = tactileTap(
        duration: 0.068, sampleRate: sr, freq: 783.99, overtone: 2.0, gain: 0.070)
    case .error:
      let first = tactileTap(
        duration: 0.050, sampleRate: sr, freq: 246.94, overtone: 1.2, gain: 0.070)
      let gap = [Float](repeating: 0, count: Int(sr * 0.032))
      let second = tactileTap(
        duration: 0.062, sampleRate: sr, freq: 196.00, overtone: 1.2, gain: 0.072)
      samples = first + gap + second
    }
    return wavData(samples: samples, sampleRate: UInt32(sr))
  }

  private nonisolated static func tactileTap(
    duration: Double, sampleRate: Double, freq: Double, overtone: Double, gain: Double
  ) -> [Float] {
    let count = Int(duration * sampleRate)
    var out = [Float](repeating: 0, count: count)
    for i in 0..<count {
      let t = Double(i) / sampleRate
      let u = Double(i) / Double(max(1, count - 1))
      let attack = min(1.0, t / 0.0035)
      let smoothAttack = 0.5 - 0.5 * cos(attack * .pi)
      let fundamentalEnv = exp(-t * 58.0) * (1.0 - pow(u, 4.0))
      let overtoneEnv = exp(-t * 135.0) * (1.0 - u)
      let fundamental = sin(2.0 * .pi * freq * t) * fundamentalEnv
      let harmonic = sin(2.0 * .pi * (freq * overtone) * t) * overtoneEnv * 0.24
      out[i] = Float((fundamental + harmonic) * smoothAttack * gain)
    }
    return out
  }

  private nonisolated static func wavData(samples: [Float], sampleRate: UInt32) -> Data {
    let byteCount = UInt32(samples.count * 2)
    var data = Data(capacity: 44 + Int(byteCount))

    func appendUInt32(_ v: UInt32) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    func appendUInt16(_ v: UInt16) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    data.append(contentsOf: "RIFF".utf8)
    appendUInt32(36 + byteCount)
    data.append(contentsOf: "WAVE".utf8)
    data.append(contentsOf: "fmt ".utf8)
    appendUInt32(16)
    appendUInt16(1)
    appendUInt16(1)
    appendUInt32(sampleRate)
    appendUInt32(sampleRate * 2)
    appendUInt16(2)
    appendUInt16(16)
    data.append(contentsOf: "data".utf8)
    appendUInt32(byteCount)

    for s in samples {
      let clamped = max(-1.0, min(1.0, s))
      var intSample = Int16(clamped * 32767.0).littleEndian
      withUnsafeBytes(of: &intSample) { data.append(contentsOf: $0) }
    }
    return data
  }
}

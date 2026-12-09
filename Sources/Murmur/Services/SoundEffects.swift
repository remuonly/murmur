import AppKit
import Foundation

enum SoundCue: CaseIterable, Sendable {
  case start
  case lockHandsFree
  case stop
  case cancel
  case copied
}

@MainActor
final class SoundEffects: NSObject, NSSoundDelegate {
  static let shared = SoundEffects()

  private var cache: [SoundCue: Data] = [:]
  private var activeSounds: [NSSound] = []

  private override init() {
    super.init()
    for cue in SoundCue.allCases {
      cache[cue] = Self.synthesize(cue)
    }
  }

  func play(_ cue: SoundCue, enabled: Bool) {
    guard enabled, let data = cache[cue], let sound = NSSound(data: data) else { return }
    sound.delegate = self
    if sound.play() { activeSounds.append(sound) }
  }

  nonisolated func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
    let identifier = ObjectIdentifier(sound)
    Task { @MainActor in
      self.activeSounds.removeAll { ObjectIdentifier($0) == identifier }
    }
  }

  static func synthesize(_ cue: SoundCue) -> Data {
    let sr = 44_100.0
    let samples: [Float]
    switch cue {
    case .start:
      // Warm, tactile, crisp macOS-style muted marimba/felt tap (no sci-fi pitch glide)
      samples = tactileTap(
        duration: 0.055, sampleRate: sr, freq: 523.25, overtone: 1.5, gain: 0.085)
    case .lockHandsFree:
      // Clean, subtle double-tap chime (C5 -> G5, pure steady pitches)
      let first = tactileTap(
        duration: 0.048, sampleRate: sr, freq: 523.25, overtone: 2.0, gain: 0.075)
      let gap = [Float](repeating: 0, count: Int(sr * 0.022))
      let second = tactileTap(
        duration: 0.068, sampleRate: sr, freq: 783.99, overtone: 2.0, gain: 0.075)
      samples = first + gap + second
    case .stop:
      // Quiet, grounded low muted release tap (F4)
      samples = tactileTap(
        duration: 0.048, sampleRate: sr, freq: 349.23, overtone: 1.5, gain: 0.080)
    case .cancel:
      // Soft damped low thud (C4)
      samples = tactileTap(
        duration: 0.052, sampleRate: sr, freq: 261.63, overtone: 1.25, gain: 0.070)
    case .copied:
      // Airy, whisper-light crystal confirmation (G5)
      samples = tactileTap(
        duration: 0.072, sampleRate: sr, freq: 783.99, overtone: 2.0, gain: 0.072)
    }
    return wavData(samples: samples, sampleRate: UInt32(sr))
  }

  /// Generates a clean, natural damped percussive resonance with a warm fundamental and gentle decaying overtone.
  private static func tactileTap(
    duration: Double, sampleRate: Double, freq: Double, overtone: Double, gain: Double
  ) -> [Float] {
    let count = Int(duration * sampleRate)
    var out = [Float](repeating: 0, count: count)
    for i in 0..<count {
      let t = Double(i) / sampleRate
      let u = Double(i) / Double(max(1, count - 1))
      // Ultra-smooth 3ms rounded attack (zero click pop) + natural exponential wooden/felt decay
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

  private static func wavData(samples: [Float], sampleRate: UInt32) -> Data {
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

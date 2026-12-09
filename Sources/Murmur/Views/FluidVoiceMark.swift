import SwiftUI

/// Precision Optical Liquid Bars voice visualizer (7 bars in compact HUD/popover, 24 bars in acoustic monitor).
/// Zero muddied radial blur halos, zero flat-line silent dots — pure Apple acoustic instrument geometry.
struct FluidVoiceMark: View {
  var bands: [Double]
  var level: Double
  var active: Bool
  var finalizing: Bool = false
  var handsFree: Bool = false
  var smart: Bool = false
  var barCount: Int = 7
  var barWidth: CGFloat = 2.5
  var barSpacing: CGFloat = 2.5
  var height: CGFloat = 18

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var computedWidth: CGFloat {
    let count = max(1, barCount)
    return CGFloat(count) * barWidth + CGFloat(max(0, count - 1)) * barSpacing
  }

  var body: some View {
    TimelineView(
      .animation(minimumInterval: 1.0 / 60.0, paused: (!active && !finalizing) || reduceMotion)
    ) { timeline in
      let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate
      Canvas { context, size in
        drawBars(in: &context, size: size, time: t)
      }
    }
    .frame(width: computedWidth, height: height)
    .accessibilityHidden(true)
  }

  private func drawBars(in context: inout GraphicsContext, size: CGSize, time: Double) {
    let midY = size.height / 2
    let w = size.width
    let breathing = (sin(time * 2.6) + 1.0) * 0.5
    let shading: GraphicsContext.Shading =
      smart
      ? .linearGradient(
        Gradient(
          colors: colorScheme == .dark
            ? [
              Color(red: 0.455, green: 0.682, blue: 1.0),
              Color(red: 0.659, green: 0.643, blue: 1.0),
            ]
            : [
              Color(red: 0.169, green: 0.384, blue: 1.0),
              Color(red: 0.369, green: 0.361, blue: 0.902),
            ]
        ),
        startPoint: CGPoint(x: 0, y: 0),
        endPoint: CGPoint(x: w, y: size.height)
      )
      : .color(colorScheme == .dark ? Color.white.opacity(0.92) : Color.primary.opacity(0.86))

    // Finalizing: bars converge into a single luminous breathing optical pearl.
    if finalizing {
      let pearlD: CGFloat = min(size.height * 0.42, 6.2) * (0.86 + 0.24 * breathing)
      let center = CGPoint(x: w / 2, y: midY)
      let ringR = pearlD * (0.88 + 0.32 * breathing)
      let ringRect = CGRect(
        x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2)
      let pearlRect = CGRect(
        x: center.x - pearlD / 2, y: center.y - pearlD / 2, width: pearlD, height: pearlD)

      let ringColor: Color =
        smart
        ? MurmurColor.smartAccent(for: colorScheme)
        : (colorScheme == .dark ? .white : .primary)
      context.stroke(
        Path(ellipseIn: ringRect),
        with: .color(ringColor.opacity(0.28 * (1.0 - breathing * 0.55))),
        style: StrokeStyle(lineWidth: 1.0)
      )
      context.fill(Path(ellipseIn: pearlRect), with: shading)
      return
    }

    let count = max(1, barCount)
    let minBarH = max(barWidth, 3.0)
    let maxBarH = max(minBarH + 2, size.height - 1.5)
    let clampedLevel = active ? min(1.0, max(0.0, level)) : 0.0

    for idx in 0..<count {
      let u = count == 1 ? 0.5 : Double(idx) / Double(count - 1)
      let centered = (u - 0.5) * 2.0
      // Smooth Gaussian acoustic envelope so outer bars taper naturally like Apple's hardware meters.
      let envelope = exp(-centered * centered * (count > 10 ? 1.85 : 2.15))

      let energy: Double
      if active {
        let sampled = sampleBand(at: u)
        // Subtle organic shimmer when listening quietly so bars feel alive without jitter.
        let idleWave = 0.14 + 0.10 * sin(time * 3.6 + Double(idx) * 0.72)
        let dynamic = (sampled * 0.78 + clampedLevel * 0.22) * 1.15
        energy = min(1.0, max(idleWave * (0.65 + 0.35 * envelope), dynamic))
      } else {
        // Calm, balanced resting silhouette (used in idle/review states).
        energy = 0.14 + 0.24 * envelope
      }

      let shaped = pow(energy, 0.85) * (0.28 + 0.72 * envelope)
      let barH = min(maxBarH, max(minBarH, minBarH + CGFloat(shaped) * (maxBarH - minBarH)))
      let x = CGFloat(idx) * (barWidth + barSpacing)
      let rect = CGRect(x: x, y: midY - barH / 2, width: barWidth, height: barH)
      let barPath = Path(roundedRect: rect, cornerRadius: barWidth / 2, style: .continuous)

      let opacity = active ? (0.48 + 0.52 * min(1.0, energy + 0.22)) : (0.42 + 0.38 * envelope)
      context.drawLayer { layer in
        layer.opacity = opacity
        layer.fill(barPath, with: shading)
      }
    }
  }

  private func sampleBand(at u: Double) -> Double {
    guard !bands.isEmpty else { return level }
    let pos = u * Double(bands.count - 1)
    let lo = max(0, min(bands.count - 1, Int(floor(pos))))
    let hi = max(0, min(bands.count - 1, lo + 1))
    let frac = pos - Double(lo)
    return bands[lo] * (1 - frac) + bands[hi] * frac
  }
}

/// Crisp Apple hardware-inspired live recording dot (system red + delicate breathing ring) for hands-free lock.
struct HandsFreeRecordDot: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { timeline in
      let cycle =
        reduceMotion
        ? 0.4
        : (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8)) / 1.8
      let ease = 1.0 - pow(1.0 - cycle, 2.2)
      Canvas { context, size in
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let ringR: CGFloat = reduceMotion ? 4.4 : (2.4 + CGFloat(ease) * 3.0)
        let ringAlpha: Double = reduceMotion ? 0.32 : ((1.0 - ease) * (colorScheme == .dark ? 0.55 : 0.42))
        let ringRect = CGRect(
          x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2)
        context.stroke(
          Path(ellipseIn: ringRect),
          with: .color(Color.red.opacity(ringAlpha)),
          style: StrokeStyle(lineWidth: 1.0)
        )

        let coreR: CGFloat = 2.6
        let coreRect = CGRect(
          x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
        context.fill(
          Path(ellipseIn: coreRect),
          with: .color(Color.red.opacity(colorScheme == .dark ? 0.96 : 0.90))
        )
      }
    }
    .frame(width: 11, height: 11)
    .accessibilityLabel("免提录音已锁定")
  }
}

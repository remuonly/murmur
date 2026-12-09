#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

func renderIcon(pixelSize: Int) -> NSBitmapImageRep {
  let s = CGFloat(pixelSize)
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: pixelSize,
    pixelsHigh: pixelSize,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
  )!
  rep.size = NSSize(width: s, height: s)

  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let ctx = NSGraphicsContext.current!.cgContext
  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)
  ctx.interpolationQuality = .high

  let cs = CGColorSpaceCreateDeviceRGB()

  // macOS standard icon inset & continuous squircle
  let inset = s * 0.098
  let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
  let corner = rect.width * 0.2237
  let squircle = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
  let center = CGPoint(x: rect.midX, y: rect.midY)

  // Soft ambient drop shadow
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.018),
    blur: s * 0.036,
    color: CGColor(colorSpace: cs, components: [0.02, 0.03, 0.08, 0.44])!
  )
  ctx.addPath(squircle)
  ctx.setFillColor(CGColor(colorSpace: cs, components: [0.07, 0.08, 0.13, 1.0])!)
  ctx.fillPath()
  ctx.restoreGState()

  // Clip to squircle for liquid glass interior
  ctx.saveGState()
  ctx.addPath(squircle)
  ctx.clip()

  // 1. Deep liquid obsidian-slate glass base gradient
  let baseGrad = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.16, 0.19, 0.28, 1.0])!,
      CGColor(colorSpace: cs, components: [0.08, 0.09, 0.16, 1.0])!,
      CGColor(colorSpace: cs, components: [0.04, 0.05, 0.09, 1.0])!,
    ] as CFArray,
    locations: [0.0, 0.52, 1.0]
  )!
  ctx.drawLinearGradient(
    baseGrad,
    start: CGPoint(x: rect.minX, y: rect.maxY),
    end: CGPoint(x: rect.maxX, y: rect.minY),
    options: []
  )

  // 2. Smooth internal starlight-indigo & ice-cyan optical caustics (no sharp clip seams)
  let upperBloom = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.54, 0.62, 1.0, 0.34])!,
      CGColor(colorSpace: cs, components: [0.34, 0.44, 0.90, 0.11])!,
      CGColor(colorSpace: cs, components: [0.10, 0.12, 0.25, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.46, 1.0]
  )!
  ctx.drawRadialGradient(
    upperBloom,
    startCenter: CGPoint(x: rect.midX - rect.width * 0.16, y: rect.maxY - rect.height * 0.08),
    startRadius: 0,
    endCenter: CGPoint(x: rect.midX - rect.width * 0.08, y: rect.midY + rect.height * 0.12),
    endRadius: rect.width * 0.78,
    options: []
  )

  let lowerCaustic = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.42, 0.84, 0.98, 0.24])!,
      CGColor(colorSpace: cs, components: [0.36, 0.64, 0.95, 0.06])!,
      CGColor(colorSpace: cs, components: [0.0, 0.0, 0.0, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )!
  ctx.drawRadialGradient(
    lowerCaustic,
    startCenter: CGPoint(x: rect.midX + rect.width * 0.24, y: rect.minY + rect.height * 0.12),
    startRadius: 0,
    endCenter: CGPoint(x: rect.midX + rect.width * 0.16, y: rect.minY + rect.height * 0.18),
    endRadius: rect.width * 0.64,
    options: []
  )

  // 3. Silky overhead specular dome glow (pure radial, zero edge seam)
  let domeGlow = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.20])!,
      CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.05])!,
      CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.45, 1.0]
  )!
  ctx.drawRadialGradient(
    domeGlow,
    startCenter: CGPoint(x: rect.midX, y: rect.maxY + rect.height * 0.06),
    startRadius: 0,
    endCenter: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.08),
    endRadius: rect.width * 0.72,
    options: []
  )

  // 4. Sculpted central frosted glass lens ring (subtle depth halo behind wave)
  let lensRadius = rect.width * 0.34
  let lensGlow = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.76, 0.84, 1.0, 0.18])!,
      CGColor(colorSpace: cs, components: [0.56, 0.66, 1.0, 0.06])!,
      CGColor(colorSpace: cs, components: [0.0, 0.0, 0.0, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
  )!
  ctx.drawRadialGradient(
    lensGlow,
    startCenter: center,
    startRadius: 0,
    endCenter: center,
    endRadius: lensRadius * 1.25,
    options: []
  )

  // 5. Dual-layered balanced harmonic vocal wave (centered upward crest, tapered smoothly to 0 alpha at edges)
  let waveLeft = rect.minX + rect.width * 0.11
  let waveRight = rect.maxX - rect.width * 0.11
  let waveSpan = waveRight - waveLeft

  func balancedWavePath(amp: CGFloat, cycles: Double, phaseShift: Double, invert: Double = 1.0) -> CGPath {
    let p = CGMutablePath()
    let steps = 200
    for i in 0...steps {
      let u = Double(i) / Double(steps)
      let x = waveLeft + CGFloat(u) * waveSpan
      // Symmetric Gaussian-Hann window centered at 0.5 so crest peaks gracefully in center
      let centered = (u - 0.5) * 2.0  // -1 ... +1
      let env = exp(-centered * centered * 3.1) * pow(sin(u * .pi), 0.75)
      let w = cos(centered * .pi * cycles + phaseShift) * invert
      let y = center.y + CGFloat(w * env) * amp
      if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    return p
  }

  // Back iridescent wave (slightly wider, phase-shifted harmonic)
  ctx.saveGState()
  let backPath = balancedWavePath(amp: rect.height * 0.21, cycles: 1.85, phaseShift: 0.72, invert: -1.0)
  ctx.setLineCap(.round)
  ctx.setLineJoin(.round)
  ctx.setShadow(
    offset: .zero,
    blur: s * 0.028,
    color: CGColor(colorSpace: cs, components: [0.56, 0.66, 1.0, 0.60])!
  )
  ctx.addPath(backPath)
  ctx.setLineWidth(max(1.2, rect.width * 0.038))
  ctx.replacePathWithStrokedPath()
  ctx.clip()
  let backGrad = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.46, 0.72, 1.0, 0.0])!,
      CGColor(colorSpace: cs, components: [0.56, 0.68, 1.0, 0.65])!,
      CGColor(colorSpace: cs, components: [0.76, 0.64, 1.0, 0.88])!,
      CGColor(colorSpace: cs, components: [0.46, 0.86, 0.98, 0.65])!,
      CGColor(colorSpace: cs, components: [0.46, 0.86, 0.98, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.22, 0.50, 0.78, 1.0]
  )!
  ctx.drawLinearGradient(
    backGrad,
    start: CGPoint(x: waveLeft, y: center.y),
    end: CGPoint(x: waveRight, y: center.y),
    options: []
  )
  ctx.restoreGState()

  // Front luminous platinum-white wave (graceful centered upward crest)
  ctx.saveGState()
  let frontPath = balancedWavePath(amp: rect.height * 0.26, cycles: 2.0, phaseShift: 0.0, invert: 1.0)
  ctx.setLineCap(.round)
  ctx.setLineJoin(.round)
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.005),
    blur: s * 0.024,
    color: CGColor(colorSpace: cs, components: [0.84, 0.92, 1.0, 0.65])!
  )
  ctx.addPath(frontPath)
  ctx.setLineWidth(max(1.6, rect.width * 0.052))
  ctx.replacePathWithStrokedPath()
  ctx.clip()
  let frontGrad = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [0.78, 0.88, 1.0, 0.0])!,
      CGColor(colorSpace: cs, components: [0.88, 0.93, 1.0, 0.72])!,
      CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!,
      CGColor(colorSpace: cs, components: [0.86, 0.95, 1.0, 0.72])!,
      CGColor(colorSpace: cs, components: [0.78, 0.92, 1.0, 0.0])!,
    ] as CFArray,
    locations: [0.0, 0.20, 0.50, 0.80, 1.0]
  )!
  ctx.drawLinearGradient(
    frontGrad,
    start: CGPoint(x: waveLeft, y: center.y),
    end: CGPoint(x: waveRight, y: center.y),
    options: []
  )
  ctx.restoreGState()

  // 6. Crisp optical glass rim highlight
  let rimInset = max(1.0, s * 0.004)
  let rimRect = rect.insetBy(dx: rimInset, dy: rimInset)
  let rimPath = CGPath(
    roundedRect: rimRect,
    cornerWidth: corner - rimInset,
    cornerHeight: corner - rimInset,
    transform: nil
  )
  ctx.saveGState()
  ctx.addPath(rimPath)
  ctx.setLineWidth(max(1.0, s * 0.007))
  ctx.replacePathWithStrokedPath()
  ctx.clip()
  let rimGrad = CGGradient(
    colorsSpace: cs,
    colors: [
      CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.56])!,
      CGColor(colorSpace: cs, components: [0.72, 0.80, 1.0, 0.16])!,
      CGColor(colorSpace: cs, components: [0.58, 0.78, 1.0, 0.32])!,
    ] as CFArray,
    locations: [0.0, 0.5, 1.0]
  )!
  ctx.drawLinearGradient(
    rimGrad,
    start: CGPoint(x: rect.midX, y: rect.maxY),
    end: CGPoint(x: rect.midX, y: rect.minY),
    options: []
  )
  ctx.restoreGState()

  ctx.restoreGState()
  NSGraphicsContext.restoreGraphicsState()
  return rep
}

let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "script"
let iconsetURL = URL(fileURLWithPath: outputDir).appendingPathComponent("AppIcon.iconset")
let icnsURL = URL(fileURLWithPath: outputDir).appendingPathComponent("AppIcon.icns")
let previewURL = URL(fileURLWithPath: outputDir).appendingPathComponent("AppIconPreview.png")

try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
  let rep = renderIcon(pixelSize: px)
  let png = rep.representation(using: .png, properties: [:])!
  try png.write(to: iconsetURL.appendingPathComponent(name))
  if px == 1024 {
    try png.write(to: previewURL)
  }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
  fputs("iconutil failed\n", stderr)
  exit(1)
}
try? FileManager.default.removeItem(at: iconsetURL)
print("Generated \(icnsURL.path)")

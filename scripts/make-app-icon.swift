// Draws the 1024x1024 app icon: a lantern-lit arched doorway in a night wood with fireflies.
// Deterministic (seeded) and dependency-free: CoreGraphics + ImageIO only. No text.
//
//   swift scripts/make-app-icon.swift [output.png]      (make app-icon)
//
// Palette: the Night woods set in docs/design/screens-approved.html. The PNG has no alpha
// channel (the App Store rejects icons with one) and no rounded corners (iOS masks it).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size: CGFloat = 1024
let outPath =
  CommandLine.arguments.count > 1
  ? CommandLine.arguments[1] : "App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(
    colorSpace: space,
    components: [
      CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
      CGFloat(hex & 0xFF) / 255, alpha,
    ])!
}

// Night palette (docs/design/screens-approved.html) plus the warm lantern tones.
let page = rgb(0x08141A)
let bg = rgb(0x0E1D22)
let surface = rgb(0x16292D)
let surface2 = rgb(0x1D3438)
let firefly: UInt32 = 0xFFD35C

struct SplitMix {
  var state: UInt64
  mutating func next() -> CGFloat {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return CGFloat((z ^ (z >> 31)) >> 11) / CGFloat(1 << 53)
  }
}

guard
  let ctx = CGContext(
    data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
else { fatalError("no bitmap context") }
// Top-left origin, y down.
ctx.translateBy(x: 0, y: size)
ctx.scaleBy(x: 1, y: -1)
ctx.interpolationQuality = .high
ctx.setAllowsAntialiasing(true)

func linear(_ colors: [CGColor], _ stops: [CGFloat], from: CGPoint, to: CGPoint) {
  let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)!
  ctx.drawLinearGradient(
    g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func radial(
  _ colors: [CGColor], _ stops: [CGFloat], center: CGPoint, radius: CGFloat,
  scaleY: CGFloat = 1
) {
  let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)!
  ctx.saveGState()
  ctx.translateBy(x: center.x, y: center.y)
  ctx.scaleBy(x: 1, y: scaleY)
  ctx.drawRadialGradient(
    g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: radius, options: [])
  ctx.restoreGState()
}

/// A soft glow: bright core fading to transparent.
func glow(_ center: CGPoint, radius: CGFloat, hex: UInt32 = firefly, strength: CGFloat = 1) {
  radial(
    [rgb(hex, 0.95 * strength), rgb(hex, 0.38 * strength), rgb(hex, 0.0)], [0, 0.35, 1],
    center: center, radius: radius)
}

func archPath(centerX: CGFloat, baseY: CGFloat, width: CGFloat, height: CGFloat) -> CGPath {
  let r = width / 2
  let p = CGMutablePath()
  p.move(to: CGPoint(x: centerX - r, y: baseY))
  p.addLine(to: CGPoint(x: centerX - r, y: baseY - height + r))
  p.addArc(
    center: CGPoint(x: centerX, y: baseY - height + r), radius: r, startAngle: .pi,
    endAngle: 0, clockwise: false)
  p.addLine(to: CGPoint(x: centerX + r, y: baseY))
  p.closeSubpath()
  return p
}

// MARK: Sky

linear([page, bg, surface], [0, 0.55, 1], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: size))

var rng = SplitMix(state: 0x4D57_5046)

// Stars, only in the open sky above the canopy gap.
for _ in 0..<46 {
  let x = 120 + rng.next() * 784
  let y = 40 + rng.next() * 260
  let r = 0.9 + rng.next() * 1.6
  ctx.setFillColor(rgb(0xEAF2E3, 0.25 + rng.next() * 0.5))
  ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
}

// Warm haze behind the doorway lifts the whole centre.
glow(CGPoint(x: 512, y: 600), radius: 560, strength: 0.34)

// MARK: Trees (far to near)

/// A tapered trunk with a slight lean, plus a few forking branch stubs.
func trunk(x: CGFloat, topWidth: CGFloat, baseWidth: CGFloat, lean: CGFloat, color: CGColor) {
  let p = CGMutablePath()
  p.move(to: CGPoint(x: x - topWidth / 2 + lean, y: -20))
  p.addLine(to: CGPoint(x: x + topWidth / 2 + lean, y: -20))
  p.addCurve(
    to: CGPoint(x: x + baseWidth / 2, y: 900),
    control1: CGPoint(x: x + topWidth / 2 + lean * 0.2, y: 300),
    control2: CGPoint(x: x + baseWidth / 2 - 6, y: 640))
  p.addLine(to: CGPoint(x: x - baseWidth / 2, y: 900))
  p.addCurve(
    to: CGPoint(x: x - topWidth / 2 + lean, y: -20),
    control1: CGPoint(x: x - baseWidth / 2 + 6, y: 640),
    control2: CGPoint(x: x - topWidth / 2 + lean * 0.2, y: 300))
  ctx.setFillColor(color)
  ctx.addPath(p)
  ctx.fillPath()
}

// Far: misty and low contrast.
for (i, x) in [60, 190, 330, 700, 840, 970].enumerated() {
  let w = 34 + rng.next() * 26
  trunk(
    x: CGFloat(x), topWidth: w * 0.7, baseWidth: w, lean: (rng.next() - 0.5) * 30,
    color: rgb(i % 2 == 0 ? 0x16292D : 0x142629))
}
// Mist band between far and mid trees.
linear(
  [rgb(0x1D3438, 0), rgb(0x1D3438, 0.55), rgb(0x1D3438, 0)], [0, 0.5, 1],
  from: CGPoint(x: 0, y: 560), to: CGPoint(x: 0, y: 860))

// Mid: darker, closer.
for x in [120, 270, 760, 910] {
  let w = 56 + rng.next() * 30
  trunk(
    x: CGFloat(x), topWidth: w * 0.75, baseWidth: w * 1.15, lean: (rng.next() - 0.5) * 24,
    color: rgb(0x0C1A1F))
}

// Canopy: dark leaf masses closing in from the top corners and across the top.
func leaves(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ color: CGColor) {
  ctx.setFillColor(color)
  ctx.fillEllipse(in: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
}
for _ in 0..<26 {
  let x = rng.next() * 1100 - 40
  let edge = min(x, 1024 - x)
  // Heavier at the corners, with a gap of sky over the doorway.
  let y = -30 + rng.next() * (120 + max(0, 240 - edge) * 0.8)
  let r = 55 + rng.next() * 85
  leaves(x, y, r, r * 0.78, rgb(rng.next() > 0.5 ? 0x08141A : 0x0A181D))
}

// MARK: The old tree with the doorway

let doorX: CGFloat = 512
let doorBase: CGFloat = 836
let doorW: CGFloat = 238
let doorH: CGFloat = 372

// Trunk body, wide at the root flare.
let tree = CGMutablePath()
tree.move(to: CGPoint(x: 330, y: -20))
tree.addLine(to: CGPoint(x: 694, y: -20))
tree.addCurve(
  to: CGPoint(x: 706, y: 700), control1: CGPoint(x: 706, y: 220), control2: CGPoint(x: 690, y: 520))
tree.addCurve(
  to: CGPoint(x: 800, y: 900), control1: CGPoint(x: 712, y: 790), control2: CGPoint(x: 760, y: 860))
tree.addLine(to: CGPoint(x: 224, y: 900))
tree.addCurve(
  to: CGPoint(x: 318, y: 700), control1: CGPoint(x: 264, y: 860), control2: CGPoint(x: 312, y: 790))
tree.addCurve(
  to: CGPoint(x: 330, y: -20), control1: CGPoint(x: 334, y: 520), control2: CGPoint(x: 318, y: 220))
tree.closeSubpath()
ctx.saveGState()
ctx.addPath(tree)
ctx.clip()
linear(
  [rgb(0x050D11), rgb(0x0B1A1F), rgb(0x142A2E)], [0, 0.55, 1],
  from: CGPoint(x: 330, y: 0), to: CGPoint(x: 700, y: 0))
// Bark: faint vertical furrows.
var bark = SplitMix(state: 0xBA2C)
for _ in 0..<26 {
  let x = 320 + bark.next() * 390
  let w = 2 + bark.next() * 4
  ctx.setFillColor(rgb(0x050D11, 0.35 + bark.next() * 0.3))
  ctx.fill(CGRect(x: x, y: -20, width: w, height: 940))
}
// Lantern light rakes across the bark nearest the door.
radial(
  [rgb(0xE9A92C, 0.30), rgb(0xE9A92C, 0.10), rgb(0xE9A92C, 0)], [0, 0.5, 1],
  center: CGPoint(x: doorX, y: 640), radius: 340)
ctx.restoreGState()

// Door frame: warm-lit wood.
let outer = archPath(centerX: doorX, baseY: doorBase + 8, width: doorW + 54, height: doorH + 36)
ctx.addPath(outer)
ctx.setFillColor(rgb(0x2B1D14))
ctx.fillPath()
ctx.saveGState()
ctx.addPath(outer)
ctx.clip()
linear(
  [rgb(0x7A4B22), rgb(0x3A2615), rgb(0x24170F)], [0, 0.5, 1],
  from: CGPoint(x: 0, y: 440), to: CGPoint(x: 0, y: 850))
ctx.restoreGState()

// Lit opening.
let door = archPath(centerX: doorX, baseY: doorBase, width: doorW, height: doorH)
ctx.saveGState()
ctx.addPath(door)
ctx.clip()
radial(
  [rgb(0xFFF1B8), rgb(firefly), rgb(0xE9A92C), rgb(0x9A5A1C)], [0, 0.32, 0.72, 1],
  center: CGPoint(x: doorX, y: 690), radius: 250, scaleY: 1.3)
// Window mullions: a cross and a curved head rail, so it reads as a lantern-lit arched window.
ctx.setFillColor(rgb(0x3A2615))
ctx.fill(CGRect(x: doorX - 6, y: 440, width: 12, height: 420))
ctx.fill(CGRect(x: doorX - 130, y: 620, width: 260, height: 12))
ctx.fill(CGRect(x: doorX - 130, y: 740, width: 260, height: 12))
ctx.restoreGState()
// Inner rim shadow on the frame.
ctx.addPath(door)
ctx.setStrokeColor(rgb(0x1A0F08, 0.85))
ctx.setLineWidth(5)
ctx.strokePath()

// Sill.
ctx.setFillColor(rgb(0x4A3220))
ctx.fill(CGRect(x: doorX - doorW / 2 - 34, y: doorBase, width: doorW + 68, height: 18))
ctx.setFillColor(rgb(0x8A5A2B, 0.8))
ctx.fill(CGRect(x: doorX - doorW / 2 - 34, y: doorBase, width: doorW + 68, height: 3))

// Bloom: light bleeding past the frame.
glow(CGPoint(x: doorX, y: 650), radius: 380, strength: 0.42)

// MARK: Ground and path

let ground = CGMutablePath()
ground.move(to: CGPoint(x: -10, y: 900))
ground.addCurve(
  to: CGPoint(x: 1034, y: 880), control1: CGPoint(x: 260, y: 840), control2: CGPoint(x: 760, y: 830))
ground.addLine(to: CGPoint(x: 1034, y: 1034))
ground.addLine(to: CGPoint(x: -10, y: 1034))
ground.closeSubpath()
ctx.saveGState()
ctx.addPath(ground)
ctx.clip()
linear([rgb(0x142A2E), rgb(0x0A171B), page], [0, 0.55, 1], from: CGPoint(x: 0, y: 850), to: CGPoint(x: 0, y: 1024))
// Lamplight pooling on the grass and a little path to the door.
radial(
  [rgb(firefly, 0.55), rgb(0xE9A92C, 0.2), rgb(0xE9A92C, 0)], [0, 0.5, 1],
  center: CGPoint(x: doorX, y: 880), radius: 330, scaleY: 0.34)
let path = CGMutablePath()
path.move(to: CGPoint(x: doorX - 112, y: doorBase + 16))
path.addLine(to: CGPoint(x: doorX + 112, y: doorBase + 16))
path.addCurve(
  to: CGPoint(x: doorX + 330, y: 1040), control1: CGPoint(x: doorX + 130, y: 920),
  control2: CGPoint(x: doorX + 250, y: 970))
path.addLine(to: CGPoint(x: doorX - 330, y: 1040))
path.addCurve(
  to: CGPoint(x: doorX - 112, y: doorBase + 16), control1: CGPoint(x: doorX - 250, y: 970),
  control2: CGPoint(x: doorX - 130, y: 920))
path.closeSubpath()
ctx.addPath(path)
ctx.clip()
linear(
  [rgb(0xE9A92C, 0.62), rgb(0x8A5A2B, 0.30), rgb(0x2B1D14, 0.2)], [0, 0.55, 1],
  from: CGPoint(x: 0, y: doorBase), to: CGPoint(x: 0, y: 1030))
ctx.restoreGState()

// Grass tufts along the ground line.
var grass = SplitMix(state: 0x6A55)
for _ in 0..<70 {
  let x = grass.next() * 1024
  let baseY = 870 + grass.next() * 150 + (abs(x - 512) < 160 ? 40 : 0)
  let h = 18 + grass.next() * 34
  let lean = (grass.next() - 0.5) * 22
  let lit = max(0, 1 - abs(x - 512) / 420)
  ctx.setStrokeColor(rgb(lit > 0.45 ? 0x3E5A2E : 0x0A171B, 0.5 + lit * 0.3))
  ctx.setLineWidth(3.5)
  ctx.setLineCap(.round)
  ctx.move(to: CGPoint(x: x, y: baseY))
  ctx.addQuadCurve(to: CGPoint(x: x + lean, y: baseY - h), control: CGPoint(x: x + lean * 0.2, y: baseY - h * 0.6))
  ctx.strokePath()
}

// MARK: Hanging lantern

// Branch arm and chain.
ctx.setStrokeColor(rgb(0x050D11))
ctx.setLineWidth(14)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 700, y: 330))
ctx.addQuadCurve(to: CGPoint(x: 820, y: 322), control: CGPoint(x: 760, y: 296))
ctx.strokePath()
ctx.setStrokeColor(rgb(0x2B1D14))
ctx.setLineWidth(4)
ctx.move(to: CGPoint(x: 800, y: 322))
ctx.addLine(to: CGPoint(x: 800, y: 398))
ctx.strokePath()
glow(CGPoint(x: 800, y: 440), radius: 150, strength: 0.9)
let lamp = archPath(centerX: 800, baseY: 478, width: 46, height: 78)
ctx.addPath(lamp)
ctx.setFillColor(rgb(0x2B1D14))
ctx.fillPath()
let lampGlass = archPath(centerX: 800, baseY: 472, width: 32, height: 62)
ctx.saveGState()
ctx.addPath(lampGlass)
ctx.clip()
radial([rgb(0xFFF6D0), rgb(firefly), rgb(0xE9A92C)], [0, 0.5, 1], center: CGPoint(x: 800, y: 448), radius: 30)
ctx.restoreGState()
ctx.setFillColor(rgb(0x2B1D14))
ctx.fill(CGRect(x: 770, y: 478, width: 60, height: 8))
ctx.fillEllipse(in: CGRect(x: 794, y: 392, width: 12, height: 12))

// MARK: Fireflies

let flies: [(CGFloat, CGFloat, CGFloat, UInt32)] = [
  (290, 560, 1.0, firefly), (214, 420, 0.7, firefly), (360, 330, 0.55, 0xCFE8A0),
  (610, 300, 0.8, firefly), (880, 520, 1.0, firefly), (930, 700, 0.6, 0xCFE8A0),
  (150, 740, 0.85, firefly), (420, 940, 0.7, firefly), (640, 960, 0.9, firefly),
  (760, 820, 0.55, 0xCFE8A0), (96, 590, 0.5, firefly), (560, 190, 0.5, firefly),
]
for (x, y, s, hex) in flies {
  glow(CGPoint(x: x, y: y), radius: 52 * s, hex: hex, strength: 0.85)
  ctx.setFillColor(rgb(0xFFFBE0))
  let r = 6.5 * s
  ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
}

// MARK: Vignette

radial(
  [rgb(0x050D11, 0), rgb(0x050D11, 0), rgb(0x050D11, 0.5)], [0, 0.62, 1],
  center: CGPoint(x: 512, y: 540), radius: 780)

// MARK: Write

guard let image = ctx.makeImage() else { fatalError("no image") }
let url = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(
  at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fatalError("cannot write \(outPath)") }
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("PNG write failed") }
print("wrote \(outPath) (\(Int(size))x\(Int(size)))")

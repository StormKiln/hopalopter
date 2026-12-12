import SwiftUI
import MWPKit  // Palette; required under member-import visibility

/// Nine fireflies drifting up through the Now Playing window (Canvas + TimelineView). They
/// pause with the story and whenever the app isn't in front, and are hidden entirely with Reduce
/// Motion.
struct Fireflies: View {
  /// False freezes the timeline (story paused), so no frames are drawn.
  var animating = true
  var count = 9
  var period: Double = 7
  /// Frames are drawn at most this often. The drift takes seconds, so 30 a second looks the same
  /// as the display's 60 or 120 and draws (and blurs) half or a quarter as many.
  static let frameInterval: Double = 1.0 / 30
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.palette) private var palette
  /// The timeline kept drawing every frame with the app in the background (Now Playing left open
  /// and the phone locked: all night at bedtime), so it stops unless the app is active (#116).
  @Environment(\.scenePhase) private var scenePhase

  private struct Particle {
    var x: Double  // start, 0...1 of width
    var y: Double  // start, 0...1 of height
    var dx: Double  // drift in points
    var dy: Double
    var delay: Double  // 0...1 of the period
  }

  /// Fixed, seeded layout (10–90% across, 20–90% down; drift ±30 x, −20…−70 y).
  private static func particles(_ count: Int) -> [Particle] {
    var rng = SplitMix(seed: 0x4D57_5046)
    return (0..<count).map { _ in
      Particle(
        x: 0.1 + rng.next() * 0.8, y: 0.2 + rng.next() * 0.7,
        dx: rng.next() * 60 - 30, dy: -20 - rng.next() * 50, delay: rng.next())
    }
  }

  var body: some View {
    Group {
      if !reduceMotion {
        let paused = !animating || scenePhase != .active
        TimelineView(.animation(minimumInterval: Self.frameInterval, paused: paused)) { timeline in
          Canvas { context, size in
            draw(&context, size, time: timeline.date.timeIntervalSinceReferenceDate)
          }
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func draw(_ context: inout GraphicsContext, _ size: CGSize, time: Double) {
    let glow = palette.firefly
    for p in Self.particles(count) {
      let phase = (time / period + p.delay).truncatingRemainder(dividingBy: 1)
      let opacity = Self.opacity(at: phase)
      // ease-in-out drift, like the mockup's CSS keyframes
      let eased = phase < 0.5 ? 2 * phase * phase : 1 - pow(-2 * phase + 2, 2) / 2
      let center = CGPoint(x: p.x * size.width + p.dx * eased, y: p.y * size.height + p.dy * eased)
      var halo = context
      halo.opacity = opacity * 0.45
      halo.addFilter(.blur(radius: 5))
      halo.fill(
        Path(ellipseIn: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)),
        with: .color(glow))
      var dot = context
      dot.opacity = opacity
      dot.fill(
        Path(ellipseIn: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6)),
        with: .color(glow))
    }
  }

  /// 0 → 1 by 25%, 0.8 at 70%, 0 at the end.
  static func opacity(at phase: Double) -> Double {
    switch phase {
    case ..<0.25: phase / 0.25
    case ..<0.7: 1 - (phase - 0.25) / 0.45 * 0.2
    default: 0.8 * (1 - (phase - 0.7) / 0.3)
    }
  }
}

/// Tiny deterministic generator so the fireflies keep their places between frames.
private struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> Double {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    z ^= z >> 31
    return Double(z >> 11) / Double(1 << 53)
  }
}

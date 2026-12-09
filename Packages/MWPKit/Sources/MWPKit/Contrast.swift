import Foundation

/// An sRGB colour as plain numbers (Sendable), with WCAG contrast helpers.
public struct RGB: Sendable, Equatable {
  public var r, g, b: Double

  public init(r: Double, g: Double, b: Double) {
    self.r = r
    self.g = g
    self.b = b
  }

  /// `#RRGGBB`; nil when malformed.
  public init?(hexString: String) {
    guard hexString.count == 7, hexString.hasPrefix("#"),
      let v = UInt32(hexString.dropFirst(), radix: 16)
    else { return nil }
    self.init(
      r: Double((v >> 16) & 0xFF) / 255, g: Double((v >> 8) & 0xFF) / 255,
      b: Double(v & 0xFF) / 255)
  }

  /// `self` with `top` laid over it at `opacity`.
  public func blended(with top: RGB, opacity a: Double) -> RGB {
    RGB(r: r * (1 - a) + top.r * a, g: g * (1 - a) + top.g * a, b: b * (1 - a) + top.b * a)
  }

  /// WCAG 2 relative luminance.
  public var luminance: Double {
    func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
  }

  public func contrast(with other: RGB) -> Double {
    let (l1, l2) = (luminance, other.luminance)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }
}

/// How strongly the art tints the page, and which ink secondary text uses, so text keeps
/// WCAG AA contrast (4.5:1) on the tinted background.
public struct TintPlan: Equatable, Sendable {
  public static let preferredOpacity = 0.55
  public static let minimumContrast = 4.5

  public var opacity: Double
  public var secondaryUsesInk: Bool

  public init(opacity: Double, secondaryUsesInk: Bool) {
    self.opacity = opacity
    self.secondaryUsesInk = secondaryUsesInk
  }

  /// The strongest tint (up to 0.55) at which both inks pass; failing that, keep a tint of at
  /// least 0.35 and use ink for secondary text; failing that, the strongest tint ink passes on.
  public static func make(bg: RGB, tint: RGB, ink: RGB, inkSoft: RGB) -> TintPlan {
    let steps = stride(from: preferredOpacity, through: 0, by: -0.05).map { $0 }
    func passes(_ text: RGB, _ a: Double) -> Bool {
      text.contrast(with: bg.blended(with: tint, opacity: a)) >= minimumContrast
    }
    if let a = steps.first(where: { $0 >= 0.35 && passes(ink, $0) && passes(inkSoft, $0) }) {
      return TintPlan(opacity: a, secondaryUsesInk: false)
    }
    if let a = steps.first(where: { $0 >= 0.35 && passes(ink, $0) }) {
      return TintPlan(opacity: a, secondaryUsesInk: true)
    }
    let a = steps.first { passes(ink, $0) } ?? 0
    return TintPlan(opacity: a, secondaryUsesInk: !passes(inkSoft, a))
  }
}

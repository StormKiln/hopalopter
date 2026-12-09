import SwiftUI

public struct Palette: Sendable {
  public let bg: Color
  public let surface: Color
  public let surface2: Color
  public let ink: Color
  public let inkSoft: Color
  public let firefly: Color
  public let berry: Color
}

public enum Theme {
  public static let morning = Palette(
    bg: Color(hex: 0xE6EEE4), surface: Color(hex: 0xFBFDF8), surface2: Color(hex: 0xEEF4EC),
    ink: Color(hex: 0x1D3427), inkSoft: Color(hex: 0x4E6656),
    firefly: Color(hex: 0xE9A92C), berry: Color(hex: 0xA63D63))

  public static let night = Palette(
    bg: Color(hex: 0x0E1D22), surface: Color(hex: 0x16292D), surface2: Color(hex: 0x1D3438),
    ink: Color(hex: 0xEAF2E3), inkSoft: Color(hex: 0xA9BDB0),
    firefly: Color(hex: 0xFFD35C), berry: Color(hex: 0xE583A8))

  public static func palette(for scheme: ColorScheme) -> Palette {
    scheme == .dark ? night : morning
  }
}

extension Color {
  /// sRGB colour from a 24-bit `0xRRGGBB` value.
  public init(hex: UInt32) {
    self.init(
      .sRGB,
      red: Double((hex >> 16) & 0xFF) / 255,
      green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255,
      opacity: 1)
  }

  /// `#RRGGBB` (uppercase) of this colour resolved in the default environment.
  public var hex: String {
    let r = resolve(in: EnvironmentValues())
    func byte(_ v: Float) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
    return String(format: "#%02X%02X%02X", byte(r.red), byte(r.green), byte(r.blue))
  }
}

extension Font {
  /// Young Serif title face, scaling with Dynamic Type relative to `style`.
  public static func title(_ style: Font.TextStyle) -> Font {
    .custom(Brand.titleFont, size: style.baseSize, relativeTo: style)
  }

  /// Atkinson Hyperlegible Next body face, scaling with Dynamic Type relative to `style`.
  public static func body(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
    .custom(Brand.bodyFontName(for: weight), size: style.baseSize, relativeTo: style)
  }
}

extension Font.TextStyle {
  /// Default iOS point size at the "large" content size category.
  var baseSize: CGFloat {
    switch self {
    case .largeTitle: 34
    case .title: 28
    case .title2: 22
    case .title3: 20
    case .headline, .body: 17
    case .callout: 16
    case .subheadline: 15
    case .footnote: 13
    case .caption: 12
    case .caption2: 11
    @unknown default: 17
    }
  }
}

/// The arched "lantern window": top corners fully round (radius = width / 2), bottom 28 pt.
public struct LanternShape: Shape {
  public static let bottomRadius: CGFloat = 28

  public init() {}

  public func path(in rect: CGRect) -> Path {
    let top = min(rect.width / 2, rect.height)
    let bottom = min(Self.bottomRadius, rect.width / 2, max(rect.height - top, 0))
    var p = Path()
    p.move(to: CGPoint(x: rect.minX, y: rect.minY + top))
    p.addArc(
      center: CGPoint(x: rect.minX + top, y: rect.minY + top), radius: top,
      startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
    p.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY))
    p.addArc(
      center: CGPoint(x: rect.maxX - top, y: rect.minY + top), radius: top,
      startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
    p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
    p.addArc(
      center: CGPoint(x: rect.maxX - bottom, y: rect.maxY - bottom), radius: bottom,
      startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
    p.addLine(to: CGPoint(x: rect.minX + bottom, y: rect.maxY))
    p.addArc(
      center: CGPoint(x: rect.minX + bottom, y: rect.maxY - bottom), radius: bottom,
      startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
    p.closeSubpath()
    return p
  }
}

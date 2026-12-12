import MWPKit
import SwiftUI
import UIKit

// MARK: - Palette in the environment

extension EnvironmentValues {
  /// The Morning or Night palette for the current colour scheme (set at the root).
  @Entry var palette: Palette = Theme.morning
}

/// Puts the palette for the current colour scheme into the environment.
struct PaletteProvider: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  func body(content: Content) -> some View {
    content.environment(\.palette, Theme.palette(for: scheme))
  }
}

extension View {
  func providesPalette() -> some View { modifier(PaletteProvider()) }
}

extension Palette {
  /// Hairlines and empty tracks: ink at 12% (the mockup's `--line`).
  var line: Color { ink.opacity(0.12) }
  /// The soft halo around firefly buttons and selected tiles (`--firefly-glow`).
  var fireflyGlow: Color { firefly.opacity(0.36) }
}

// MARK: - Type (exact mockup sizes, scaled with Dynamic Type)

extension Font {
  /// Young Serif at `size` pt, scaling like `style`.
  static func serif(_ size: CGFloat, _ style: Font.TextStyle = .title) -> Font {
    .custom(Brand.titleFont, size: size, relativeTo: style)
  }

  /// Atkinson Hyperlegible Next at `size` pt, scaling like `style`.
  static func sans(
    _ size: CGFloat, _ weight: Font.Weight = .regular, _ style: Font.TextStyle = .body
  ) -> Font {
    .custom(Brand.bodyFontName(for: weight), size: size, relativeTo: style)
  }
}

// MARK: - Colours from profile and catalog hex strings

extension Color {
  /// `#RRGGBB` (as stored on profiles and collections); nil when malformed.
  init?(hexString: String?) {
    guard let s = hexString, s.count == 7, s.hasPrefix("#"),
      let v = UInt32(s.dropFirst(), radix: 16)
    else { return nil }
    self.init(hex: v)
  }

  /// A deeper, more saturated version of a pastel avatar colour, for small listen dots
  /// (the mockup pairs #F6D6E1 with #E58FB0 and #D5E6F7 with #7FB0DE).
  func dotTone() -> Color {
    var h: CGFloat = 0
    var s: CGFloat = 0
    var b: CGFloat = 0
    var a: CGFloat = 0
    UIColor(self).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    return Color(hue: h, saturation: min(1, max(0.36, s * 3)), brightness: b * 0.9)
  }

  /// Multiplies brightness (for placeholder gradients).
  func shaded(_ factor: CGFloat) -> Color {
    var h: CGFloat = 0
    var s: CGFloat = 0
    var b: CGFloat = 0
    var a: CGFloat = 0
    UIColor(self).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    return Color(hue: h, saturation: s, brightness: min(1, b * factor))
  }
}

// MARK: - Avatars

struct AvatarView: View {
  let symbol: String
  let colorHex: String
  var size: CGFloat = 34
  var ringWidth: CGFloat = 2
  @Environment(\.palette) private var palette

  var body: some View {
    Text(symbol)
      .font(.system(size: size * 0.53))
      .frame(width: size, height: size)
      .background(Circle().fill(Color(hexString: colorHex) ?? palette.surface2))
      .overlay(Circle().strokeBorder(palette.bg, lineWidth: ringWidth))
      .accessibilityHidden(true)
  }
}

/// Overlapping avatars (`.stack` in the mockup).
struct AvatarStack: View {
  let avatars: [(id: String, symbol: String, colorHex: String)]
  var size: CGFloat = 34

  var body: some View {
    HStack(spacing: -size * 0.3) {
      ForEach(avatars, id: \.id) { a in
        AvatarView(symbol: a.symbol, colorHex: a.colorHex, size: size)
      }
    }
  }
}

// MARK: - Section header ("Up next" … "Season 1")

struct SectionHeader: View {
  let title: String
  var caption: String?
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(title)
        .font(.serif(20, .title3))
        .foregroundStyle(palette.ink)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 12)
      if let caption {
        Text(caption).font(.sans(14, .regular, .subheadline)).foregroundStyle(palette.inkSoft)
      }
    }
    .padding(.top, 26)
    .padding(.bottom, 12)
  }
}

// MARK: - Buttons

/// Press feedback without the system's dimming: a gentle squash, or a slight fade with
/// Reduce Motion.
struct SquishButtonStyle: ButtonStyle {
  var scale: CGFloat = 0.96
  func makeBody(configuration: Configuration) -> some View {
    Squish(label: configuration.label, pressed: configuration.isPressed, scale: scale)
  }

  private struct Squish<Label: View>: View {
    let label: Label
    let pressed: Bool
    let scale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      if reduceMotion {
        label.opacity(pressed ? 0.7 : 1)
      } else {
        label
          .scaleEffect(pressed ? scale : 1)
          .animation(.spring(response: 0.25, dampingFraction: 0.7), value: pressed)
      }
    }
  }
}

/// A row-sized button that keeps its colours when disabled (the label sets them).
struct RowButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
  }
}

extension EnvironmentValues {
  /// How far the iPad's floating mini player card reaches up from the bottom of the window, 0
  /// when it isn't showing (and always 0 on iPhone, where the tab bar's accessory insets the
  /// screens itself). Every screen's vertical ScrollView adds it as bottom content margin
  /// (`clearsMiniPlayer`), so its last row can scroll to above the card. The system does not
  /// do this here: the card sits over the split view, and neither the root screens nor the
  /// screens pushed on them get a safe-area inset for it.
  @Entry var miniPlayerClearance: CGFloat = 0
}

extension View {
  /// For a screen's vertical ScrollView: room at the end for the mini player card.
  func clearsMiniPlayer() -> some View { modifier(ClearsMiniPlayer()) }
}

private struct ClearsMiniPlayer: ViewModifier {
  @Environment(\.miniPlayerClearance) private var clearance
  func body(content: Content) -> some View {
    content.contentMargins(.bottom, clearance, for: .scrollContent)
  }
}

/// The navigation bar of a root screen (Home, Stories, Family). The screens draw their own
/// headers, so on iPhone there is no bar. On iPad's split layout the bar stays, empty, clear and
/// inline, because the system's sidebar toggle lives in it: with the sidebar hidden (by the user,
/// or by the system in a narrow window) it is the way back, and the system keeps it clear of
/// the window controls and handles an overlay sidebar.
struct RootNavigationBar: ViewModifier {
  @Environment(\.horizontalSizeClass) private var sizeClass

  func body(content: Content) -> some View {
    content
      .toolbar(sizeClass == .regular ? .visible : .hidden, for: .navigationBar)
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(.hidden, for: .navigationBar)
  }
}

extension View {
  func rootNavigationBar() -> some View { modifier(RootNavigationBar()) }
}

/// Zooms Now Playing out of the mini player; a plain sheet with Reduce Motion.
struct NowPlayingZoom: ViewModifier {
  let namespace: Namespace.ID
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    if reduceMotion {
      content
    } else {
      content.navigationTransition(.zoom(sourceID: NowPlayingTransition.id, in: namespace))
    }
  }
}

/// The big round firefly Play with its glow, optionally ringed with progress.
/// Sets an accessibility identifier only when there is one (an empty one would hide a label).
struct OptionalIdentifier: ViewModifier {
  let identifier: String?
  func body(content: Content) -> some View {
    if let identifier { content.accessibilityIdentifier(identifier) } else { content }
  }
}

struct FireflyPlayButton: View {
  let isPlaying: Bool
  var progress: Double?
  var size: CGFloat = 64
  let label: String
  var identifier: String?
  let action: () -> Void
  @Environment(\.palette) private var palette

  var body: some View {
    Button(action: action) {
      ZStack {
        Circle().fill(palette.fireflyGlow).frame(width: size + 16, height: size + 16)
        if let progress, progress > 0 {
          Circle()
            .trim(from: 0, to: min(1, progress))
            .stroke(palette.firefly, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .frame(width: size + 12, height: size + 12)
        }
        Circle().fill(palette.firefly).frame(width: size, height: size)
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
          .font(.system(size: size * 0.38, weight: .bold))
          .foregroundStyle(Color(hex: 0x1D1A10))
          .offset(x: isPlaying ? 0 : 2)
          .contentTransition(.symbolEffect(.replace))
      }
      .frame(width: size + 16, height: size + 16)
      .contentShape(Circle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.92))
    .accessibilityLabel(label)
    .modifier(OptionalIdentifier(identifier: identifier))
    .sensoryFeedback(.impact(weight: .medium), trigger: isPlaying)
  }
}

// MARK: - Notices

/// A small, non-blocking message (a story that couldn't start, a catalog that didn't load).
struct NoticeBanner: View {
  let text: String
  @Environment(\.palette) private var palette
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.circle")
        .font(.system(size: 17, weight: .semibold))
        .accessibilityHidden(true)
      Text(text)
        .font(.sans(15, .semibold, .subheadline))
        .fixedSize(horizontal: false, vertical: true)
    }
    .foregroundStyle(palette.ink)
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(Capsule().fill(palette.surface))
    .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.15), radius: 12, y: 6)
    .accessibilityElement(children: .combine)
  }
}

// MARK: - Pill buttons

/// A full-width capsule button label: `.primary` is ink on the page, `.secondary` a quiet
/// surface pill, `.destructive` berry text. Always at least 56 pt tall.
struct PillLabel: View {
  enum Kind { case primary, secondary, destructive }
  let title: String
  var systemImage: String?
  var kind: Kind = .primary
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(spacing: 10) {
      if let systemImage {
        Image(systemName: systemImage).font(.system(size: 18, weight: .semibold))
          .accessibilityHidden(true)
      }
      Text(title)
    }
    .font(kind == .primary ? .sans(20, .bold, .title3) : .sans(17, .semibold))
    .foregroundStyle(foreground)
    .frame(maxWidth: .infinity, minHeight: kind == .primary ? 64 : 56)
    .padding(.horizontal, 16)
    .background(Capsule().fill(background))
    .contentShape(Capsule())
  }

  private var foreground: Color {
    switch kind {
    case .primary: palette.surface
    case .secondary: palette.ink
    case .destructive: palette.berry
    }
  }

  private var background: Color {
    switch kind {
    case .primary: palette.ink
    case .secondary: palette.surface
    case .destructive: palette.surface
    }
  }
}

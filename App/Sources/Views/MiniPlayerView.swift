import MWPKit
import SwiftUI

/// The persistent mini player above the tabs. Tapping it opens Now Playing with a zoom
/// transition from this card (matched geometry).
struct MiniPlayerView: View {
  enum Style {
    /// In the tab bar's bottom accessory: the system draws the capsule around it.
    case accessory
    /// A free-standing card with its own background and shadow (iPad detail column).
    case card
  }

  let namespace: Namespace.ID
  var style: Style = .card
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    let np = app.nowPlaying
    HStack(spacing: 6) {
      CoverArtView(url: np.artworkURL, accentHex: accent)
        .frame(width: artSize, height: artSize)
        .clipShape(RoundedRectangle(cornerRadius: style == .accessory ? artSize / 2 : 12))
      VStack(alignment: .leading, spacing: 1) {
        Text(np.title)
          .font(.sans(15, .bold, .subheadline))
          .foregroundStyle(palette.ink)
          .lineLimit(1)
        Text(shortSubtitle)
          .font(.sans(12, .regular, .caption))
          .foregroundStyle(palette.inkSoft)
          .lineLimit(1)
      }
      .padding(.leading, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
      .accessibilityHint("Opens the player")
      .accessibilityAddTraits(.isButton)
      .accessibilityIdentifier("mini.title")

      Button {
        Task { await app.audio.togglePlayPause() }
      } label: {
        Image(systemName: app.engine.isPlaying ? "pause.fill" : "play.fill")
          .font(.system(size: 22, weight: .bold))
          .contentTransition(.symbolEffect(.replace))
          .opacity(app.cast.isHoldingCommand ? 0.25 : 1)
          .overlay {
            // A tap is waiting for the Cast session (reconnecting to the speaker).
            if app.cast.isHoldingCommand { ProgressView() }
          }
          .frame(width: buttonSize, height: buttonSize)
          .contentShape(Rectangle())
      }
      .accessibilityLabel(app.engine.isPlaying ? "Pause" : "Play")
      .accessibilityValue(app.cast.isHoldingCommand ? "Reconnecting" : "")
      Button {
        Task { await app.audio.next() }
      } label: {
        Image(systemName: "forward.end.fill")
          .font(.system(size: 20, weight: .bold))
          .frame(width: buttonSize, height: buttonSize)
          .contentShape(Rectangle())
      }
      .accessibilityLabel("Next story")
      .disabled(!app.engine.hasNext)
      .opacity(app.engine.hasNext ? 1 : 0.35)
    }
    .buttonStyle(SquishButtonStyle(scale: 0.88))
    .foregroundStyle(palette.ink)
    .padding(.vertical, 2)
    .padding(.leading, style == .accessory ? 6 : 10)
    .padding(.trailing, 2)
    .modifier(Chrome(style: style, progress: np.progress))
    .matchedTransitionSource(id: NowPlayingTransition.id, in: namespace)
    .onTapGesture { app.showNowPlaying = true }
    .accessibilityAction(named: "Open player") { app.showNowPlaying = true }
    .accessibilityActions {
      if let place = np.place {
        Button(place.menuTitle) { app.goToCurrentSeason() }
      }
    }
    .contextMenu {
      if let place = np.place {
        Button(place.menuTitle, systemImage: "list.bullet") { app.goToCurrentSeason() }
      }
    }
    // Last, so the actions above stay where they were: this only wraps them.
    .modifier(CardIdentity(style: style))
  }

  private var artSize: CGFloat { style == .accessory ? 36 : 44 }
  /// Still at least 44 pt (the minimum tap target) inside the accessory.
  private var buttonSize: CGFloat { style == .accessory ? 44 : 56 }

  /// The card's surface, progress line and shadow; in the accessory the surface and progress
  /// line clipped to the system's capsule (the system draws the shadow).
  private struct Chrome: ViewModifier {
    let style: Style
    let progress: Double
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
      switch style {
      case .accessory:
        // Opaque like the design's card, so the title stays readable over cover art.
        content
          .background(palette.surface)
          .overlay(alignment: .bottomLeading) { progressLine }
          .clipShape(Capsule())
          .contentShape(Capsule())
      case .card:
        content
          .background(palette.surface)
          .overlay(alignment: .bottomLeading) { progressLine }
          .clipShape(RoundedRectangle(cornerRadius: 20))
          .contentShape(RoundedRectangle(cornerRadius: 20))
          .shadow(
            color: scheme == .dark ? .black.opacity(0.6) : Color(hex: 0x1D3427).opacity(0.28),
            radius: 18, y: 10
          )
      }
    }

    private var progressLine: some View {
      GeometryReader { geo in
        Rectangle()
          .fill(palette.firefly)
          .frame(width: geo.size.width * progress, height: style == .accessory ? 2 : 3)
          .frame(maxHeight: .infinity, alignment: .bottom)
      }
      .allowsHitTesting(false)
    }
  }

  /// Names the free-standing card as a whole (its frame is what must clear content and the
  /// sidebar); its title and buttons stay separate elements inside it. The accessory is the
  /// system's, and wrapping it changes what the accessibility audit sees behind it.
  private struct CardIdentity: ViewModifier {
    let style: Style

    @ViewBuilder func body(content: Content) -> some View {
      if style == .card {
        content.accessibilityElement(children: .contain).accessibilityIdentifier("mini.card")
      } else {
        content
      }
    }
  }

  /// "Legends, season 1".
  private var shortSubtitle: String {
    guard let ep = app.engine.current, let index = app.catalog.index,
      let season = index.season(ep.seasonId), let c = index.collection(season.collectionId)
    else { return "" }
    let name = c.subtitle.flatMap { $0.isEmpty ? nil : $0 } ?? c.title
    return "\(name), season \(season.number)"
  }

  private var accent: String? {
    app.engine.current.flatMap { app.catalog.index?.collection(forEpisode: $0.id)?.accentColor }
  }
}

enum NowPlayingTransition {
  static let id = "now-playing"
}

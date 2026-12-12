import MWPKit
import SwiftUI

/// The heart on a story: Now Playing, story rows, search results and the Favourites list.
///
/// It acts on every selected listener (see `FavouritesModel`): filled when all of them have the
/// story, half filled when only some do, outlined when none do, and disabled with nobody
/// selected. It is its own button, a separate hit target from "play this row".
struct HeartButton: View {
  let episodeId: String
  /// The side of the touch target: 56 pt on Now Playing, 44 pt on rows.
  let target: CGFloat
  /// With a row's height: the whole trailing column of the row is the heart's touch target.
  let fillsHeight: Bool
  let identifier: String
  /// The icon scales with Dynamic Type, but stays inside its touch target.
  @ScaledMetric private var iconSize: CGFloat
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Counts taps, so the haptic fires for this person's tap and not for a heart that arrived
  /// by sync.
  @State private var taps = 0

  /// `iconSize` is the icon's size at the default text size.
  init(
    episodeId: String, target: CGFloat = 44, iconSize: CGFloat = 22, fillsHeight: Bool = false,
    identifier: String
  ) {
    self.episodeId = episodeId
    self.target = target
    self.fillsHeight = fillsHeight
    self.identifier = identifier
    _iconSize = ScaledMetric(wrappedValue: iconSize, relativeTo: .body)
  }

  var body: some View {
    let state = app.hearts.heart(for: episodeId)
    Button {
      taps += 1
      Task { await app.toggleFavourite(episodeId) }
    } label: {
      HeartShape(
        fill: state.fill, size: min(iconSize, target - 12), reduceMotion: reduceMotion
      )
      .frame(width: target, height: fillsHeight ? nil : target)
      .frame(maxHeight: fillsHeight ? .infinity : nil)
      .frame(minHeight: target)
      .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.85))
    .disabled(!state.isEnabled)
    .opacity(state.isEnabled ? 1 : 0.4)
    .sensoryFeedback(.impact(weight: .light), trigger: taps)
    .accessibilityLabel(state.label)
    .accessibilityValue(state.value)
    .accessibilityIdentifier(identifier)
  }
}

/// The heart drawn as an outline with a fill over it: all of it, the left half, or none.
private struct HeartShape: View {
  let fill: HeartFill
  let size: CGFloat
  let reduceMotion: Bool
  @Environment(\.palette) private var palette

  var body: some View {
    ZStack {
      Image(systemName: "heart")
        .foregroundStyle(fill == .empty ? palette.ink : palette.berry)
      Image(systemName: "heart.fill")
        .foregroundStyle(palette.berry)
        .opacity(fill == .empty ? 0 : 1)
        .scaleEffect(fill == .empty ? 0.4 : 1)
        // A half heart: the fill is cut at the middle.
        .mask(alignment: .leading) {
          Rectangle().frame(width: fill == .partial ? size * 0.5 : size * 2)
        }
    }
    .font(.system(size: size, weight: .semibold))
    .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.6), value: fill)
    .accessibilityHidden(true)
  }
}

extension View {
  /// A story row's heart as a VoiceOver action on the row, for people who reach the row and
  /// not the heart button beside it.
  func heartAction(_ episodeId: String) -> some View {
    modifier(HeartActionModifier(episodeId: episodeId))
  }
}

private struct HeartActionModifier: ViewModifier {
  let episodeId: String
  @Environment(AppContainer.self) private var app

  func body(content: Content) -> some View {
    let state = app.hearts.heart(for: episodeId)
    if state.isEnabled {
      content.accessibilityAction(named: state.label) {
        Task { await app.toggleFavourite(episodeId) }
      }
    } else {
      content
    }
  }
}

// MARK: - See all

/// Where Home's "See all" opens.
struct FavouritesRoute: Hashable {}

/// Every story the selected listeners have hearted, in library order. A heart here clears it,
/// and the story leaves the list.
struct FavouritesListView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    let tiles = app.home.favourites
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("Favourites")
          .font(.serif(34, .largeTitle))
          .foregroundStyle(palette.ink)
          .padding(.top, 6)
          .padding(.bottom, 4)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("favourites.title")
        if !app.home.listenerNames.isEmpty {
          Text("for \(app.home.listenerNames)")
            .font(.sans(14, .regular, .subheadline))
            .foregroundStyle(palette.inkSoft)
            .padding(.bottom, 12)
        }
        PlayFavouritesControls(identifierPrefix: "favourites")
        if tiles.isEmpty {
          Text("Tap the heart on a story to keep it here.")
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
            .padding(.top, 12)
        } else {
          LazyVStack(spacing: 0) {
            ForEach(tiles) { tile in FavouriteRow(tile: tile) }
          }
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 24)
      .frame(maxWidth: 820)
      .frame(maxWidth: .infinity)
    }
    .clearsMiniPlayer()
    .background(palette.bg.ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
  }
}

private struct FavouriteRow: View {
  let tile: StoryTile
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(spacing: 0) {
      Button {
        Task { await app.play(tile.id) }
      } label: {
        HStack(spacing: 14) {
          CoverArtView(
            url: tile.artworkURL,
            accentHex: app.catalog.index?.collection(forEpisode: tile.id)?.accentColor
          )
          .frame(width: 64, height: 64)
          .clipShape(RoundedRectangle(cornerRadius: 16))
          VStack(alignment: .leading, spacing: 3) {
            Text(tile.title)
              .font(.sans(17, .bold, .headline))
              .foregroundStyle(palette.ink)
              .multilineTextAlignment(.leading)
              .fixedSize(horizontal: false, vertical: true)
            Text(tile.detail)
              .font(.sans(14, .regular, .subheadline))
              .foregroundStyle(palette.inkSoft)
              .multilineTextAlignment(.leading)
              .fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("\(tile.title), \(tile.detail)")
      .accessibilityHint("Plays this story")
      .accessibilityAddTraits(.isButton)
      .accessibilityIdentifier("favourites.row.\(tile.id)")
      .heartAction(tile.id)
      HeartButton(episodeId: tile.id, fillsHeight: true, identifier: "favourites.heart.\(tile.id)")
    }
    .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
  }
}

import MWPKit
import SwiftUI

/// "Play favourites" and its shuffle toggle, under the Favourites heading on Home and on "See
/// all". Nothing is drawn when `HomeModel.playFavouritesButton` is nil (no favourites, or a Cast
/// session). Both parts are at least 44 pt tall and tall enough for their text at any Dynamic
/// Type size: the text wraps instead of being cut, and the row stacks when it no longer fits.
struct PlayFavouritesControls: View {
  /// Prefix of the accessibility identifiers: "<prefix>.play" and "<prefix>.shuffle".
  let identifierPrefix: String
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 44

  var body: some View {
    if let button = app.home.playFavouritesButton {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          play(button)
          shuffle(button)
        }
        VStack(alignment: .leading, spacing: 10) {
          play(button)
          shuffle(button)
        }
      }
      .padding(.bottom, 12)
    }
  }

  private func play(_ button: PlayFavouritesButton) -> some View {
    Button {
      Task { await app.playFavourites() }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "play.fill")
          .font(.body.weight(.semibold))
          .accessibilityHidden(true)
        Text("Play favourites")
          .font(.sans(17, .bold, .headline))
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      // Same pairing as the primary pill: the page colour on ink.
      .foregroundStyle(palette.surface)
      .padding(.horizontal, 18)
      .padding(.vertical, 8)
      .frame(minHeight: minHeight)
      .background(Capsule().fill(palette.ink))
      .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .disabled(!button.isEnabled)
    .opacity(button.isEnabled ? 1 : 0.4)
    .accessibilityLabel(button.label)
    .accessibilityHint(button.hint ?? "")
    .accessibilityIdentifier("\(identifierPrefix).play")
  }

  private func shuffle(_ button: PlayFavouritesButton) -> some View {
    Button {
      app.home.setShuffleFavourites(!button.isShuffled)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "shuffle")
          .font(.body.weight(.semibold))
          .accessibilityHidden(true)
        Text("Shuffle")
          .font(.sans(15, .semibold, .subheadline))
      }
      // On: ink with the page colour on it; off: the card colour with ink and an outline.
      .foregroundStyle(button.isShuffled ? palette.surface : palette.ink)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .frame(minHeight: minHeight)
      .background(Capsule().fill(button.isShuffled ? palette.ink : palette.surface))
      .overlay(Capsule().strokeBorder(palette.ink, lineWidth: 1.5))
      .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityLabel("Shuffle")
    .accessibilityValue(button.isShuffled ? "On" : "Off")
    .accessibilityHint("Plays the favourites in a random order")
    .accessibilityAddTraits(.isToggle)
    .accessibilityIdentifier("\(identifierPrefix).shuffle")
  }
}

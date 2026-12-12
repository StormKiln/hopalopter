import MWPKit
import SwiftUI
import UIKit

/// How the Bedtime sheet opens the saved link in Spotify: asks whether Spotify is installed, then
/// opens a URL. The system one is `UIApplication`; under the UI-test fixture (`-UITestFixture`,
/// DEBUG) nothing is launched: the link is only noted (`FixtureLinkLog`).
struct LinkOpener: Sendable {
  var canOpen: @MainActor @Sendable (URL) -> Bool
  var open: @MainActor @Sendable (URL) async -> Bool

  static let system = LinkOpener(
    canOpen: { UIApplication.shared.canOpenURL($0) },
    open: { await UIApplication.shared.open($0) })
}

private struct LinkOpenerKey: EnvironmentKey {
  static var defaultValue: LinkOpener {
    #if DEBUG
      if DebugLaunch.isUITestFixture { return .fixture }
    #endif
    return .system
  }
}

extension EnvironmentValues {
  var linkOpener: LinkOpener {
    get { self[LinkOpenerKey.self] }
    set { self[LinkOpenerKey.self] = newValue }
  }
}

#if DEBUG
  /// The last URL the fixture's opener was asked to open, shown as the Open button's value so a UI
  /// test can read it. Never in a Release build.
  @MainActor @Observable final class FixtureLinkLog {
    static let shared = FixtureLinkLog()
    var lastOpened: String?
  }

  extension LinkOpener {
    /// Spotify counts as installed, and nothing is launched.
    static let fixture = LinkOpener(
      canOpen: { _ in true },
      open: { url in
        FixtureLinkLog.shared.lastOpened = url.absoluteString
        return true
      })
  }
#endif

/// "After bedtime" in the Bedtime sheet: a grown-up pastes a Spotify album or playlist link, and
/// with one saved a short two-step flow opens it in Spotify and says what Magic Woods does at the
/// end. Changing the link sits behind the grown-up check (the sheet's own gate, locked again when
/// the sheet closes); using the saved link does not. Nothing is drawn in kid mode, which has no
/// way to this sheet anyway.
struct AfterBedtimeSection: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.linkOpener) private var opener
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 56
  @State private var gate = GrownUpGate()
  @State private var draft = ""
  @State private var invalid = false
  @State private var openFailed = false
  @FocusState private var fieldFocused: Bool

  var body: some View {
    if !app.selection.kidMode.isOn {
      let home = app.home
      let unlocked = gate.isUnlocked()
      VStack(alignment: .leading, spacing: 14) {
        Text("After bedtime")
          .font(.sans(20, .bold, .title3))
          .foregroundStyle(palette.ink)
          .accessibilityAddTraits(.isHeader)
        Text("Play a Spotify album or playlist once the stories end. Kept on this device.")
          .font(.sans(17))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)

        GrownUpCard(gate: $gate)
        if unlocked { editor(home) }
        if let link = home.bedtimeLink { steps(link) }
      }
      .padding(.bottom, 24)
      .grownUpHold($gate)
      .onAppear { draft = home.bedtimeLink?.stored ?? "" }
    }
  }

  // MARK: Editing (unlocked)

  private func editor(_ home: HomeModel) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Spotify link")
        .font(.sans(15, .semibold, .subheadline))
        .foregroundStyle(palette.inkSoft)
      // Wraps (up to a few lines) so a long link is never cut off at the edge.
      TextField(
        "Spotify link", text: $draft, prompt: Text("Paste an album or playlist link"),
        axis: .vertical
      )
      .lineLimit(1...4)
        .font(.sans(17, .regular, .body))
        .foregroundStyle(palette.ink)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .textContentType(.URL)
        .submitLabel(.done)
        .focused($fieldFocused)
        .onSubmit { save(home) }
        .onChange(of: draft) { invalid = false }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(minHeight: minHeight)
        .background(RoundedRectangle(cornerRadius: 18).fill(palette.surface))
        .accessibilityIdentifier("bedtime.link.field")
      if invalid {
        Text("That isn't a Spotify album or playlist link.")
          .font(.sans(15, .semibold, .subheadline))
          .foregroundStyle(palette.berry)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("bedtime.link.error")
      }
      HStack(spacing: 12) {
        Button {
          save(home)
        } label: {
          PillLabel(title: "Save link", kind: .primary)
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityIdentifier("bedtime.link.save")
        if home.bedtimeLink != nil {
          Button {
            _ = home.setBedtimeLink("")
            draft = ""
            invalid = false
          } label: {
            PillLabel(title: "Remove", kind: .secondary)
          }
          .buttonStyle(SquishButtonStyle())
          .accessibilityIdentifier("bedtime.link.remove")
        }
      }
    }
  }

  private func save(_ home: HomeModel) {
    fieldFocused = false  // the keyboard goes, so the message or the steps are in view
    guard home.setBedtimeLink(draft) else {
      invalid = true
      return
    }
    invalid = false
    draft = home.bedtimeLink?.stored ?? ""
  }

  // MARK: The two steps

  private func steps(_ link: SpotifyLink) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      let button = Button {
        Task { await open(link) }
      } label: {
        PillLabel(title: "1. Start the playlist in Spotify", systemImage: "arrow.up.forward.app")
      }
      .buttonStyle(SquishButtonStyle())
      .accessibilityIdentifier("bedtime.spotify.open")
      #if DEBUG
        // The fixture's opener launches nothing; the link it was given is the value.
        button.accessibilityValue(FixtureLinkLog.shared.lastOpened ?? "")
      #else
        button
      #endif
      if openFailed {
        Text("Couldn't open that link.")
          .font(.sans(15, .semibold, .subheadline))
          .foregroundStyle(palette.berry)
          .accessibilityIdentifier("bedtime.spotify.failed")
      }
      Text("2. Come back and tap Start bedtime")
        .font(.sans(17, .semibold, .body))
        .foregroundStyle(palette.ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("bedtime.spotify.step2")
      Text("Magic Woods pauses Spotify for the stories, then hands back so Spotify carries on.")
        .font(.sans(15, .regular, .subheadline))
        .foregroundStyle(palette.inkSoft)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("bedtime.spotify.note")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("bedtime.spotify.steps")
  }

  /// Opens the Spotify app's own link when it is installed, else the web link.
  private func open(_ link: SpotifyLink) async {
    let installed = opener.canOpen(SpotifyLink.installCheckURL)
    openFailed = !(await opener.open(link.openURL(spotifyInstalled: installed)))
  }
}

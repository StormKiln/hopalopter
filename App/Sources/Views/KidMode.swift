import MWPKit
import SwiftUI

/// Kid mode: one full screen in place of the tabs. The child's Continue story as big arched art,
/// a very large play and pause, and the next few stories as large art tiles. No tab bar, mini
/// player, search, Cast or AirPlay, sleep timer or Family: nothing a child could open by mistake.
/// A small lock corner is the only way out, and only for two fingers held on it for the gate's
/// full time (`app.kidGate`, kid mode's own grown-up check).
///
/// Everything plays through the app's ordinary commands (`playOrToggle`, `play`), so the place
/// is saved to the child's profile, Cast holds and rejoins, and entering or leaving never touches
/// the engine.
struct KidModeView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.horizontalSizeClass) private var sizeClass
  /// The pinned lock corner's height with its padding, so the engine notice sits below it.
  @State private var lockInset: CGFloat = 76

  private var isWide: Bool { sizeClass == .regular }

  var body: some View {
    @Bindable var app = app
    let kid = app.kidScreen
    ScrollView {
      VStack(spacing: 28) {
        if let story = kid.story {
          KidStoryArt(story: story, isWide: isWide)
          let next = kid.next
          if !next.isEmpty { KidNextRow(tiles: next, isWide: isWide) }
        } else {
          KidEmptyView()
        }
      }
      .padding(.horizontal, 20)
      .padding(.top, 8)
      .padding(.bottom, 32)
      .frame(maxWidth: isWide ? 800 : 520)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    // Pinned, so a grown-up finds it at any text size without scrolling.
    .safeAreaInset(edge: .top, spacing: 0) {
      HStack {
        Spacer(minLength: 0)
        KidLockCorner()
          .grownUpHold(
            $app.kidGate, copy: Self.leaveCopy(app.kidGate),
            onUnlocked: { Task { await app.leaveKidMode() } })
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 6)
      .frame(maxWidth: isWide ? 800 : 520)
      .frame(maxWidth: .infinity)
      .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { lockInset = $0 }
    }
    .background(palette.bg.ignoresSafeArea())
    // Below the pinned lock corner, whatever its height.
    .engineNotice(topPadding: lockInset + 4)
    .accessibilityIdentifier("kid.screen")
  }

  /// The wording for leaving: the shared hold's copy, named for kid mode.
  private static func leaveCopy(_ gate: GrownUpGate) -> GrownUpCopy {
    GrownUpCopy(
      lockedTitle: "Grown-ups only", unlockedTitle: "Leaving kid mode",
      lockedHint: gate.holdGesture(fingers: GrownUpHoldGesture.kidModeExitFingers).spokenHint,
      unlockedHint: "", actionName: "Leave kid mode", confirmTitle: "Leave kid mode?",
      confirmMessage: "Only a grown-up should do this.", confirmButton: "Leave",
      unlockedAnnouncement: "Leaving kid mode", lockedAnnouncement: "")
  }
}

// MARK: - The big story

/// The arched art with the very large play straddling its foot, and the title under it. A tap on
/// the art plays or pauses as the button does (the art itself is left out of VoiceOver: the
/// button says it).
private struct KidStoryArt: View {
  let story: ContinueCard
  let isWide: Bool
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @ScaledMetric(relativeTo: .largeTitle) private var playSize: CGFloat = 104

  private var isThisPlaying: Bool {
    app.engine.current?.id == story.episodeId && app.engine.isPlaying
  }

  /// Live progress while this story is loaded, else the saved place.
  private var progress: Double {
    guard let ep = app.catalog.index?.episode(story.episodeId), ep.durationSec > 0 else { return 0 }
    let position = app.engine.current?.id == story.episodeId ? app.engine.position : story.position
    return min(1, max(0, position / ep.durationSec))
  }

  var body: some View {
    // Grows with the text and on iPad, but never outgrows the art. The button's frame is its
    // size plus 16 (its glow).
    let size = min(playSize * (isWide ? 1.3 : 1), isWide ? 200 : 150)
    let frame = size + 16
    VStack(spacing: 14) {
      ZStack(alignment: .bottom) {
        LanternWindow(shadowRadius: 20, shadowY: 16) {
          CoverArtView(
            url: story.artworkURL,
            accentHex: app.catalog.index?.collection(forEpisode: story.episodeId)?.accentColor
          )
          .aspectRatio(1 / 0.92, contentMode: .fit)
          .frame(maxWidth: .infinity)
        }
        .padding(.bottom, frame / 2)
        .onTapGesture { Task { await app.playOrToggle(story.episodeId) } }
        .accessibilityHidden(true)
        FireflyPlayButton(
          isPlaying: isThisPlaying, progress: progress, size: size,
          label: KidScreenModel.playLabel(title: story.title, isPlaying: isThisPlaying),
          identifier: "kid.play"
        ) {
          Task { await app.playOrToggle(story.episodeId) }
        }
      }
      Text(story.title)
        .font(.serif(30, .title))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("kid.title")
    }
    // iPad: a centred, larger picture, not one that fills the screen.
    .frame(maxWidth: isWide ? 620 : .infinity)
  }
}

// MARK: - The next stories

/// The next few stories as large art tiles; a tap plays that story (at its saved place, with the
/// engine's usual rules).
///
/// Regular width (iPad, Split View): the tiles share the width the column really has, so all of
/// them fit and stay centred (`EvenRow`). Compact width: tiles of a fixed, scaled size, centred
/// when they fit and a row to scroll when they don't (large text, a narrow phone).
private struct KidNextRow: View {
  let tiles: [StoryTile]
  let isWide: Bool
  @ScaledMetric(relativeTo: .body) private var tileSize: CGFloat = 148

  var body: some View {
    Group {
      if isWide {
        EvenRow(spacing: 16, maxItemWidth: 220) {
          ForEach(tiles) { tile in KidTile(tile: tile, size: nil) }
        }
      } else {
        let size = min(tileSize, 180)
        ViewThatFits(in: .horizontal) {
          row(size)
          ScrollView(.horizontal, showsIndicators: false) {
            row(size).padding(.horizontal, 20)
          }
          .padding(.horizontal, -20)
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Next stories")
  }

  private func row(_ size: CGFloat) -> some View {
    HStack(alignment: .top, spacing: 16) {
      ForEach(tiles) { tile in KidTile(tile: tile, size: size) }
    }
  }
}

/// Lays its children out in one row, each as wide as the width offered allows (up to
/// `maxItemWidth`) so that all fit, and centres the row.
private struct EvenRow: Layout {
  var spacing: CGFloat
  var maxItemWidth: CGFloat

  private func itemWidth(_ width: CGFloat?, count: Int) -> CGFloat {
    guard let width, count > 0 else { return maxItemWidth }
    return max(0, min(maxItemWidth, (width - spacing * CGFloat(count - 1)) / CGFloat(count)))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard !subviews.isEmpty else { return .zero }
    let w = itemWidth(proposal.width, count: subviews.count)
    let h =
      subviews.map { $0.sizeThatFits(ProposedViewSize(width: w, height: nil)).height }.max() ?? 0
    return CGSize(
      width: w * CGFloat(subviews.count) + spacing * CGFloat(subviews.count - 1), height: h)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard !subviews.isEmpty else { return }
    let w = itemWidth(bounds.width, count: subviews.count)
    let total = w * CGFloat(subviews.count) + spacing * CGFloat(subviews.count - 1)
    var x = bounds.minX + (bounds.width - total) / 2
    for subview in subviews {
      subview.place(
        at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
        proposal: ProposedViewSize(width: w, height: nil))
      x += w + spacing
    }
  }
}

private struct KidTile: View {
  let tile: StoryTile
  /// A fixed square for the art, or nil to take the width the row gives.
  let size: CGFloat?
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    Button {
      Task { await app.play(tile.id) }
    } label: {
      VStack(spacing: 8) {
        art
          .clipShape(RoundedRectangle(cornerRadius: 28))
        Text(tile.title)
          .font(.sans(17, .semibold, .body))
          .foregroundStyle(palette.ink)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          // The tile is as wide as a picture, not a line: past this size a word no longer fits
          // across it and breaks mid-word. (The picture and the rest of the screen go on growing.)
          .dynamicTypeSize(...DynamicTypeSize.accessibility2)
          .frame(maxWidth: size ?? .infinity)
      }
      .frame(width: size)
      .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityLabel(KidScreenModel.tileLabel(title: tile.title))
    .accessibilityIdentifier("kid.tile.\(tile.id)")
  }

  @ViewBuilder private var art: some View {
    let cover = CoverArtView(
      url: tile.artworkURL,
      accentHex: app.catalog.index?.collection(forEpisode: tile.id)?.accentColor)
    if let size {
      cover.frame(width: size, height: size)
    } else {
      cover.aspectRatio(1, contentMode: .fit)
    }
  }
}

private struct KidEmptyView: View {
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "books.vertical.fill")
        .font(.system(size: 56))
        .foregroundStyle(palette.inkSoft)
        .accessibilityHidden(true)
      Text(KidScreenModel.emptyMessage)
        .font(.serif(30, .title))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("kid.empty")
    }
    .padding(.top, 80)
  }
}

// MARK: - The lock corner

/// The way out: a small lock, at least 132 x 64 pt so two fingers fit, that fills along its foot
/// while two fingers hold it. It is the content of `.grownUpHold`, so the hold (2 seconds), the
/// VoiceOver "Leave kid mode" action that asks to confirm, and the announcements are the shared
/// check's. A tap, one finger held for any time, or two lifted early do nothing.
private struct KidLockCorner: View {
  @Environment(\.grownUpHold) private var hold
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 64
  @ScaledMetric(relativeTo: .body) private var minWidth: CGFloat = 132
  @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 18

  /// Two fingers. (DEBUG `-KidModeOneFingerHold`: one, so a UI test, which cannot press with two,
  /// can run the real recognizer and its hooks.)
  private var exitFingers: Int {
    #if DEBUG
      DebugLaunch.kidModeExitFingers
    #else
      GrownUpHoldGesture.kidModeExitFingers
    #endif
  }

  var body: some View {
    // At accessibility text sizes the word goes: the icon alone, so the corner stays a corner.
    HStack(spacing: 8) {
      Image(systemName: "lock.fill")
        .font(.system(size: iconSize, weight: .semibold))
      if !typeSize.isAccessibilitySize {
        Text("Grown-ups")
          .font(.sans(15, .semibold, .subheadline))
      }
    }
    .foregroundStyle(palette.ink)
    .padding(.horizontal, 16)
    // At least 132 x 64 at every text size (a smaller size scales the metrics below that).
    .frame(minWidth: min(max(132, minWidth), 176), minHeight: min(max(64, minHeight), 88))
    .background(Capsule().fill(palette.surface))
    .overlay {
      if let start = hold?.pressStart {
        GrownUpProgressLine(start: start, gate: app.kidGate).clipShape(Capsule())
      }
    }
    .contentShape(Capsule())
    .grownUpHoldTarget(fingers: exitFingers)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(hold?.copy.lockedTitle ?? "Grown-ups only")
    .accessibilityHint(hold?.copy.lockedHint ?? "")
    // On the corner itself, as `GrownUpCard` does: the container's own action may not reach the
    // element VoiceOver is on.
    .accessibilityActions {
      if let hold { Button(hold.copy.actionName, action: hold.requestUnlock) }
    }
    .accessibilityIdentifier("kid.lock")
    #if DEBUG
      // `-KidModeAskToLeave`: asks to leave at once, as the "Leave kid mode" action does (UI
      // tests cannot perform a custom accessibility action).
      .task {
        if DebugLaunch.kidModeAsksToLeave { hold?.requestUnlock() }
      }
    #endif
  }
}

// MARK: - Starting it (Family)

/// "Start kid mode" on Family, shown once the grown-up check is open: picks the listener, then
/// the kid screen takes over. Family locks again on the way in.
struct StartKidModeSection: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 56
  @State private var choosing = false

  var body: some View {
    if !app.who.profiles.isEmpty {
      let start = app.who.kidModeStart
      VStack(alignment: .leading, spacing: 0) {
        SectionHeader(title: "Kid mode")
        Button {
          // One kid: no question to ask (Family's grown-up check is already open).
          if let kid = start.profileToStartNow {
            Task { await app.startKidMode(profileId: kid) }
          } else {
            choosing = true
          }
        } label: {
          HStack(spacing: 14) {
            Image(systemName: "face.smiling.inverse")
              .font(.system(size: 22, weight: .semibold))
              .foregroundStyle(palette.ink)
              .opacity(start.canStart ? 1 : 0.4)
              .frame(width: 40)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text("Start kid mode")
                .font(.sans(17, .semibold))
                .foregroundStyle(palette.ink)
                // The reason below stays full strength; only the action looks unavailable.
                .opacity(start.canStart ? 1 : 0.5)
              Text(
                start.canStart
                  ? "One big screen for one listener. Hold the lock corner with two fingers to leave."
                  : KidModeStart.noKidsMessage)
                .font(.sans(13, .regular, .footnote))
                .foregroundStyle(palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
          .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
          .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(RowButtonStyle())
        .disabled(app.isPairing || !start.canStart)
        .accessibilityIdentifier("family.kidMode.start")
        // The listeners can change under an open chooser (a sync): when it has nothing to choose
        // from any more (one kid or none left), close it.
        .onChange(of: start) {
          if case .choose = start {} else { choosing = false }
        }
        .confirmationDialog("Kid mode for", isPresented: $choosing, titleVisibility: .visible) {
          if case .choose(let kids) = start {
            ForEach(kids) { kid in
              Button(kid.name) {
                Task { await app.startKidMode(profileId: kid.id) }
              }
            }
          }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("They will only see their own stories. Hold the lock corner with two fingers to leave.")
        }
      }
    }
  }
}

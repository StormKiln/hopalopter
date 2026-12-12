import MWPKit
import SwiftUI

/// Kid mode: one full screen in place of the tabs. The child's Continue story as big arched art,
/// a very large play and pause, and the next few stories as large art tiles. No tab bar, mini
/// player, search, Cast or AirPlay, sleep timer or Family: nothing a child could open by mistake.
/// A small lock corner is the only way out, and only for a press held for the gate's full time
/// (`app.kidGate`, kid mode's own grown-up check).
///
/// Everything plays through the app's ordinary commands (`playOrToggle`, `play`), so the place
/// is saved to the child's profile, Cast holds and rejoins, and entering or leaving never touches
/// the engine.
struct KidModeView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var notice: String?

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
    }
    .background(palette.bg.ignoresSafeArea())
    .overlay(alignment: .top) {
      if let notice {
        NoticeBanner(text: notice)
          .padding(.horizontal, 20)
          .padding(.top, 72)
          .transition(.opacity)
          .onTapGesture { self.notice = nil }
      }
    }
    .onChange(of: app.engine.errorCount) { _, _ in
      guard let error = app.engine.lastError else { return }
      withAnimation { notice = error }
      AccessibilityNotification.Announcement(error).post()
    }
    .onChange(of: app.engine.lastError) { _, error in
      if error == nil { withAnimation { notice = nil } }  // a story started
    }
    .task(id: notice) {
      guard notice != nil else { return }
      try? await Task.sleep(for: .seconds(4))
      withAnimation { notice = nil }
    }
    .accessibilityIdentifier("kid.screen")
  }

  /// The wording for leaving: the shared hold's copy, named for kid mode.
  private static func leaveCopy(_ gate: GrownUpGate) -> GrownUpCopy {
    GrownUpCopy(
      lockedTitle: "Grown-ups only", unlockedTitle: "Leaving kid mode",
      lockedHint: "Press and hold for \(GrownUpGate.spoken(gate.holdDuration)) to leave kid mode.",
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
private struct KidNextRow: View {
  let tiles: [StoryTile]
  let isWide: Bool
  @ScaledMetric(relativeTo: .body) private var tileSize: CGFloat = 148

  var body: some View {
    // Centred when the tiles fit, a row to scroll when they don't (large text, a narrow phone).
    // Four across fit the iPad's 800 pt column.
    let size = min(tileSize * (isWide ? 1.3 : 1), isWide ? 170 : 180)
    ViewThatFits(in: .horizontal) {
      row(size)
      ScrollView(.horizontal, showsIndicators: false) {
        row(size).padding(.horizontal, 20)
      }
      .padding(.horizontal, -20)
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

private struct KidTile: View {
  let tile: StoryTile
  let size: CGFloat
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    Button {
      Task { await app.play(tile.id) }
    } label: {
      VStack(spacing: 8) {
        CoverArtView(
          url: tile.artworkURL,
          accentHex: app.catalog.index?.collection(forEpisode: tile.id)?.accentColor
        )
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        Text(tile.title)
          .font(.sans(17, .semibold, .body))
          .foregroundStyle(palette.ink)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(width: size)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityLabel(KidScreenModel.tileLabel(title: tile.title))
    .accessibilityIdentifier("kid.tile.\(tile.id)")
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

/// The way out: a small lock, at least 56 pt, that fills along its foot while it is held. It is
/// the content of `.grownUpHold`, so the hold (2 seconds), the VoiceOver "Leave kid mode" action
/// that asks to confirm, and the announcements are the shared check's. A quick tap does nothing.
private struct KidLockCorner: View {
  @Environment(\.grownUpHold) private var hold
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 56

  var body: some View {
    // At accessibility text sizes the word goes: the icon alone, so the corner stays a corner.
    HStack(spacing: 8) {
      Image(systemName: "lock.fill")
        .font(.system(size: 18, weight: .semibold))
      if !typeSize.isAccessibilitySize {
        Text("Grown-ups")
          .font(.sans(15, .semibold, .subheadline))
      }
    }
    .foregroundStyle(palette.ink)
    .padding(.horizontal, 16)
    .frame(minWidth: min(minHeight, 88), minHeight: min(minHeight, 88))
    .background(Capsule().fill(palette.surface))
    .overlay {
      if let start = hold?.pressStart {
        GrownUpProgressLine(start: start, gate: app.kidGate).clipShape(Capsule())
      }
    }
    .contentShape(Capsule())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(hold?.copy.lockedTitle ?? "Grown-ups only")
    .accessibilityHint(hold?.copy.lockedHint ?? "")
    .accessibilityIdentifier("kid.lock")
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
      VStack(alignment: .leading, spacing: 0) {
        SectionHeader(title: "Kid mode")
        Button {
          choosing = true
        } label: {
          HStack(spacing: 14) {
            Image(systemName: "face.smiling.inverse")
              .font(.system(size: 22, weight: .semibold))
              .foregroundStyle(palette.ink)
              .frame(width: 40)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text("Start kid mode")
                .font(.sans(17, .semibold))
                .foregroundStyle(palette.ink)
              Text("One big screen for one listener. Hold the lock corner to leave.")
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
        .disabled(app.isPairing)
        .accessibilityIdentifier("family.kidMode.start")
        .confirmationDialog("Kid mode for", isPresented: $choosing, titleVisibility: .visible) {
          ForEach(app.who.profiles) { profile in
            Button(profile.name) {
              Task { await app.startKidMode(profileId: profile.id) }
            }
          }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("They will only see their own stories. Hold the lock corner to leave.")
        }
      }
    }
  }
}

import AVKit
import MWPCore
import MWPKit
import SwiftUI
import os

extension EnvironmentValues {
  /// Secondary text colour on Now Playing: `inkSoft`, or `ink` when the art's tint leaves
  /// `inkSoft` under WCAG AA contrast.
  @Entry var nowPlayingSecondary: Color?
}

/// Full-screen player: the cover in a lantern window with fireflies, tinted by the art.
struct NowPlayingView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var tint: RGB?
  @State private var scrubbing: Double?
  @State private var choosingListeners = false

  private var plan: TintPlan? {
    tint.map {
      TintPlan.make(
        bg: RGB(palette.bg), tint: $0, ink: RGB(palette.ink), inkSoft: RGB(palette.inkSoft))
    }
  }

  var body: some View {
    let np = app.nowPlaying
    let secondary = (plan?.secondaryUsesInk ?? false) ? palette.ink : palette.inkSoft
    GeometryReader { geo in
      // Large text sizes get a smaller window; everything scrolls if it still doesn't fit.
      let scale = typeSize.isAccessibilitySize ? 0.6 : 1.0
      let windowWidth = min(geo.size.width - 90, 270 * max(1, geo.size.height / 760)) * scale
      ScrollView {
        VStack(spacing: 0) {
          LanternWindow(shadowRadius: 30, shadowY: 26) {
            ZStack {
              CoverArtView(url: np.artworkURL, accentHex: accent)
              Fireflies(animating: np.isPlaying)
            }
            .frame(width: windowWidth, height: windowWidth * 300 / 270)
          }
          .padding(.top, 20)
          .accessibilityElement()
          .accessibilityLabel("Cover of \(np.title)")
          .accessibilityAddTraits(.isImage)
          // After the cover's own accessibility element, so the heart stays a button of its own.
          .frame(maxWidth: .infinity)
          .overlay(alignment: .bottomTrailing) {
            if typeSize.isAccessibilitySize { heart(np).offset(x: 16) }
          }

          // The title and where it lives, with the heart at the end of the block: it takes no
          // height of its own, and the text keeps clear of it on both sides to stay centred.
          VStack(spacing: 0) {
            Text(np.title)
              .font(.serif(26, .title))
              .foregroundStyle(palette.ink)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.top, 22)
              .padding(.bottom, 4)
              .accessibilityAddTraits(.isHeader)
              .accessibilityIdentifier("nowplaying.title")
            // Where the story lives, as a link back to it; it takes the subtitle's place (the
            // link names the same collection, season and story number).
            if let place = np.place {
              SeasonLink(place: place)
            } else {
              Text(np.subtitle)
                .font(.sans(14, .regular, .subheadline))
                .foregroundStyle(secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          // At accessibility sizes the text needs the full width (a narrower column would push
          // Play down): the heart sits beside the smaller cover instead.
          .padding(.horizontal, typeSize.isAccessibilitySize ? 0 : 40)
          .overlay(alignment: .trailing) {
            if !typeSize.isAccessibilitySize { heart(np).offset(x: 16, y: 10) }
          }
          if let castLine = app.cast.statusLine {
            Label(castLine, systemImage: "tv.and.mediabox")
              .font(.sans(13, .semibold, .footnote))
              .foregroundStyle(palette.ink)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.top, 6)
              .accessibilityIdentifier("nowplaying.castDevice")
            StopCastingButton()
          }
          if let notice = app.cast.notice {
            // The session was lost: the speaker may still be playing, and this says so (#101).
            Label(notice, systemImage: "wifi.exclamationmark")
              .font(.sans(13, .semibold, .footnote))
              .foregroundStyle(palette.ink)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.top, 6)
              .accessibilityIdentifier("nowplaying.castNotice")
            if let speaker = app.cast.reconnectOffer {
              // The app can't tell what runs on the speaker now. A tap, after the question below,
              // is the user's own word (as the Cast button is): it never does this on its own.
              ReconnectButton(speaker: speaker, replaces: app.cast.reconnectReplacesWhatPlays)
            }
            if app.cast.canPlayHere { PlayHereButton() }
          }
          // The story's own words, under its title; a new story starts folded again.
          if let description = np.storyDescription {
            StoryDescriptionView(
              description: description, identifier: "nowplaying.description", alignment: .center,
              onPlay: nil
            )
            .id(np.episodeId)
            .padding(.top, 10)
          }

          Button {
            choosingListeners = true
          } label: {
            HStack(spacing: 8) {
              AvatarStack(
                avatars: np.listeners.map { ($0.id, $0.symbol, $0.colorHex) }, size: 26)
              Text(np.listenerNames)
                .font(.sans(13, .regular, .footnote))
                .foregroundStyle(secondary)
                .multilineTextAlignment(.leading)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(SquishButtonStyle())
          .padding(.top, 4)
          .accessibilityLabel("Listening: \(np.listenerNames)")
          .accessibilityHint("Change who's listening")

          Spacer(minLength: 8)

          Scrubber(scrubbing: $scrubbing)
          TransportControls()
            .padding(.top, 12)

          if app.castVolume.isAvailable {
            CastVolumeSlider()
              .padding(.top, 8)
          }

          Spacer(minLength: 12)

          ExtrasRow()
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .frame(minHeight: geo.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
    .environment(\.nowPlayingSecondary, secondary)
    .background {
      ZStack {
        palette.bg
        if let tint, let plan {
          tint.color
            .opacity(plan.opacity)
            .blur(radius: 60)
            .padding(-40)
            .transition(.opacity)
        }
      }
      .ignoresSafeArea()
    }
    .task(id: np.artworkURL) {
      guard let url = np.artworkURL else { return }
      let color = await ArtworkCache.shared.tint(for: url)
      withAnimation(.easeInOut(duration: 0.6)) { tint = color }
    }
    .onChange(of: np.hasStory) { _, has in if !has { dismiss() } }
    .sheet(isPresented: $choosingListeners) {
      WhoListeningView { choosingListeners = false }
        .presentationDragIndicator(.visible)
    }
  }

  /// The story's heart, 56 pt square; nothing while no story is loaded.
  @ViewBuilder private func heart(_ np: NowPlayingModel) -> some View {
    if let id = np.episodeId {
      HeartButton(episodeId: id, target: 56, iconSize: 28, identifier: "nowplaying.heart")
    }
  }

  private var accent: String? {
    app.engine.current.flatMap { app.catalog.index?.collection(forEpisode: $0.id)?.accentColor }
  }
}

// MARK: - Season link

/// Under the title: where the story lives ("Legends of Magic Woods · Season 3 · Story 10 ›").
/// Tapping it closes Now Playing and opens that season, with the story in view, to pick another.
private struct SeasonLink: View {
  let place: StoryPlace
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    Button {
      app.goToCurrentSeason()
    } label: {
      // One text with the chevron inline, so it wraps with the words at the largest sizes.
      Text("\(place.linkText) \(Image(systemName: "chevron.right"))")
        .font(.sans(14, .semibold, .subheadline))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityLabel(place.linkAccessibilityLabel)
    .accessibilityInputLabels([place.linkText, place.menuTitle])
    .accessibilityIdentifier("nowplaying.season")
  }
}

// MARK: - Scrubber

private struct Scrubber: View {
  @Binding var scrubbing: Double?
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.nowPlayingSecondary) private var secondary

  var body: some View {
    let np = app.nowPlaying
    let duration = app.engine.current?.durationSec ?? 0
    let shown = scrubbing ?? np.progress
    VStack(spacing: 8) {
      GeometryReader { geo in
        let w = geo.size.width
        ZStack(alignment: .leading) {
          Capsule().fill(palette.line).frame(height: 8)
          Capsule().fill(palette.ink).frame(width: max(8, w * shown), height: 8)
          Circle()
            .fill(palette.surface)
            .overlay(Circle().strokeBorder(palette.ink, lineWidth: 3))
            .frame(width: 22, height: 22)
            .scaleEffect(scrubbing == nil ? 1 : 1.25)
            .offset(x: w * shown - 11)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { v in scrubbing = min(1, max(0, v.location.x / w)) }
            .onEnded { _ in
              guard let target = scrubbing else { return }
              Task {
                await app.engine.seek(to: target * duration)
                scrubbing = nil
              }
            }
        )
        .animation(.spring(response: 0.25), value: scrubbing == nil)
      }
      .frame(height: 44)
      .accessibilityElement()
      .accessibilityLabel("Story position")
      .accessibilityValue("\(np.elapsed) of \(StoryText.clock(duration))")
      .accessibilityAdjustableAction { direction in
        Task { await app.engine.skip(by: direction == .increment ? 15 : -15) }
      }

      HStack {
        Text(scrubbing.map { StoryText.clock($0 * duration) } ?? np.elapsed)
        Spacer()
        Text(scrubbing.map { StoryText.remainingClock(duration - $0 * duration) } ?? np.remaining)
      }
      .font(.sans(13, .regular, .footnote))
      .monospacedDigit()
      .foregroundStyle(secondary ?? palette.inkSoft)
      .padding(.top, -10)
      // One element, so VoiceOver doesn't read the times twice (the slider above speaks
      // them too); the label starts "Elapsed" so UI tests can read the clock.
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Elapsed \(np.elapsed)")
      .accessibilityAddTraits(.isStaticText)
      .accessibilityIdentifier("nowplaying.elapsed")
    }
  }
}

// MARK: - Cast volume

/// The speaker's volume while casting: the shared slider with the speaker icon (tap to mute)
/// and a loud icon at the ends. It follows changes made anywhere (the speaker, another phone)
/// and sends the finger's. The phone's volume buttons don't change it; they show a popup with
/// the same slider (`CastVolumeHUD`).
private struct CastVolumeSlider: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.nowPlayingSecondary) private var secondary

  var body: some View {
    let volume = app.castVolume
    let device = app.cast.deviceName ?? "speaker"
    let tint = secondary ?? palette.inkSoft
    HStack(spacing: 4) {
      CastMuteButton(volume: volume, tint: tint, identifier: "nowplaying.mute")
      CastVolumeTrack(
        volume: volume, label: "Volume on \(device)", identifier: "nowplaying.volume")
      Image(systemName: "speaker.wave.3.fill")
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: 32, height: 44)
        .accessibilityHidden(true)
    }
  }
}

// MARK: - Transport

private struct TransportControls: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    let playing = app.engine.isPlaying
    HStack(spacing: 0) {
      small("backward.end.fill", "Previous story") { await app.audio.previous() }
      Spacer(minLength: 0)
      round("gobackward.15", "Back 15 seconds") { await app.engine.skip(by: -15) }
      Spacer(minLength: 0)
      Button {
        Task { await app.audio.togglePlayPause() }
      } label: {
        Image(systemName: playing ? "pause.fill" : "play.fill")
          .font(.system(size: 36, weight: .bold))
          .foregroundStyle(palette.surface)
          .contentTransition(.symbolEffect(.replace))
          .frame(width: 92, height: 92)
          .opacity(app.cast.isHoldingCommand ? 0.25 : 1)
          .overlay {
            // A tap is waiting for the Cast session (reconnecting to the speaker).
            if app.cast.isHoldingCommand {
              ProgressView().tint(palette.surface).accessibilityIdentifier("nowplaying.holding")
            }
          }
          .background(Circle().fill(palette.ink))
          .contentShape(Circle())
      }
      .buttonStyle(SquishButtonStyle(scale: 0.92))
      .accessibilityLabel(playing ? "Pause" : "Play")
      .accessibilityValue(app.cast.isHoldingCommand ? "Reconnecting" : "")
      .accessibilityIdentifier("nowplaying.play")
      .sensoryFeedback(.impact(weight: .medium), trigger: playing)
      Spacer(minLength: 0)
      round("goforward.15", "Forward 15 seconds") { await app.engine.skip(by: 15) }
      Spacer(minLength: 0)
      small("forward.end.fill", "Next story") { await app.audio.next() }
        .accessibilityIdentifier("nowplaying.next")
        .disabled(!app.engine.hasNext)
        .opacity(app.engine.hasNext ? 1 : 0.35)
    }
  }

  private func round(_ symbol: String, _ label: String, _ action: @escaping () async -> Void)
    -> some View
  {
    Button {
      Task { await action() }
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 30, weight: .semibold))
        .foregroundStyle(palette.ink)
        .frame(width: 60, height: 60)
        .contentShape(Circle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.9))
    .accessibilityLabel(label)
  }

  private func small(_ symbol: String, _ label: String, _ action: @escaping () async -> Void)
    -> some View
  {
    Button {
      Task { await action() }
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(palette.ink)
        .frame(width: 56, height: 60)
        .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.9))
    .accessibilityLabel(label)
  }
}

// MARK: - Sleep, speed, cast, AirPlay

private struct ExtrasRow: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let np = app.nowPlaying
    // Four across; two across at accessibility text sizes so labels stay whole.
    let columns = Array(
      repeating: GridItem(.flexible(), spacing: 10), count: typeSize.isAccessibilitySize ? 2 : 4)
    LazyVGrid(columns: columns, spacing: 10) {
      Menu {
        Picker("Sleep timer", selection: sleepBinding) {
          Text("Off").tag(SleepTimerMode.off)
          Text("End of story").tag(SleepTimerMode.endOfStory)
          ForEach(SleepTimerMode.minuteOptions, id: \.self) { m in
            Text("\(m) minutes").tag(SleepTimerMode.minutes(m))
          }
          // The family's bedtime: this story and the next, or more, then it stops (and fades).
          ForEach(SleepTimerMode.storyChoices, id: \.self) { n in
            Text(StoryText.sleepStories(n)).tag(SleepTimerMode.stories(n))
          }
        }
      } label: {
        ExtraLabel(title: np.sleepIsActive ? np.sleepLabel : "Sleep", active: np.sleepIsActive) {
          Image(systemName: np.sleepIsActive ? "moon.fill" : "moon")
        }
      }
      .accessibilityLabel("Sleep timer")
      .accessibilityValue(np.sleepIsActive ? np.sleepLabel : "Off")
      .accessibilityIdentifier("nowplaying.sleep")

      Menu {
        Picker("Speed", selection: rateBinding) {
          ForEach(PlaybackEngine.offeredRates, id: \.self) { r in
            Text(StoryText.rate(r)).tag(r)
          }
        }
      } label: {
        ExtraLabel(title: "Speed", active: np.canChangeRate && app.engine.rate != 1) {
          Text(np.rateLabel).font(.sans(16, .bold, .callout))
        }
      }
      .disabled(!np.canChangeRate)
      .opacity(np.canChangeRate ? 1 : 0.5)  // greyed out: the speaker plays at 1x
      .accessibilityLabel("Speed")
      .accessibilityValue(np.rateLabel)
      .accessibilityHint(np.rateUnavailableHint ?? "")

      CastTile()

      AirPlayTile()
    }
    #if DEBUG
      .overlay(alignment: .topLeading) { RouteDebugProbe() }
    #endif
  }

  private var sleepBinding: Binding<SleepTimerMode> {
    Binding(
      get: { app.engine.sleepTimer.mode },
      set: { app.audio.setSleepTimer($0) })
  }

  private var rateBinding: Binding<Float> {
    Binding(get: { app.engine.rate }, set: { app.engine.setRate($0) })
  }
}

/// Under the notice about a speaker that was lost (or didn't answer) and whose state the app
/// can't read. Starting a session replaces whatever application runs on a speaker, so it asks
/// first; when the session is still connected it only looks at the speaker again.
private struct ReconnectButton: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var asking = false
  let speaker: String
  let replaces: Bool

  var body: some View {
    Button {
      if replaces { asking = true } else { app.cast.send(.reconnectRequested) }
    } label: {
      Label("Reconnect to \(speaker)", systemImage: "arrow.triangle.2.circlepath")
        .font(.sans(13, .semibold, .footnote))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface).padding(.vertical, 6))
        .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityHint(
      replaces
        ? "Asks first. Connecting replaces what is playing on the speaker."
        : "Looks at what the speaker is playing. Nothing is sent to it."
    )
    .accessibilityIdentifier("nowplaying.castReconnect")
    .confirmationDialog(
      "Cast the story to \(speaker)?", isPresented: $asking, titleVisibility: .visible
    ) {
      Button("Cast") { app.cast.send(.reconnectRequested) }
      Button("Not now", role: .cancel) {}
    } message: {
      Text("This replaces what's playing there.")
    }
  }
}

/// Under the same notice: the story plays on this device, which it never does by itself while the
/// speaker may still be playing it.
private struct PlayHereButton: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    Button {
      app.cast.answer(.playHere)
    } label: {
      Label("Play on this \(CastQuestionPresenter.deviceWord)", systemImage: "play.fill")
        .font(.sans(13, .semibold, .footnote))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface).padding(.vertical, 6))
        .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityHint("The speaker is not stopped.")
    .accessibilityIdentifier("nowplaying.castPlayHere")
  }
}

/// Under "Playing on …": stops the speaker from the phone (the story stays here, paused).
private struct StopCastingButton: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    Button {
      app.cast.send(.stopRequested)
    } label: {
      Label(app.cast.isDetached ? "Disconnect" : "Stop casting", systemImage: "stop.fill")
        .font(.sans(13, .semibold, .footnote))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface).padding(.vertical, 6))
        .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityHint(
      app.cast.isDetached
        ? "Leaves the speaker. If this phone was the only one connected, it may stop. "
          + "The story stays here, paused."
        : "Stops the speaker. The story stays here, paused."
    )
    .accessibilityIdentifier("nowplaying.stopCasting")
  }
}

/// The Cast tile: a real button. With no Cast session it opens the SDK's device chooser
/// (`CastChooser`); while casting, the app's own sheet (`CastSpeakersSheet`: move the story to
/// another speaker, or stop), since the SDK's dialog can't switch speakers. The SDK's own button
/// is only the icon (it shows the connection state, and the SDK hides it when there is no
/// Wi-Fi), and takes no touches.
private struct CastTile: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var message: String?
  @State private var choosingSpeaker = false

  var body: some View {
    // Filled while there is a Cast session, also while it reconnects.
    let connected = app.cast.statusLine != nil
    Button {
      RouteDebug.record("cast")
      if connected {
        choosingSpeaker = true
      } else if !CastChooser.present() {
        message = "Speakers and TVs can\u{2019}t be searched for right now. Try again in a moment."
      }
    } label: {
      ExtraLabel(title: "Cast", active: connected) {
        CastButton(tint: connected ? palette.surface : palette.ink)
          .frame(width: 24, height: 22)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityLabel(CastButton.accessibilityLabel)
    .accessibilityValue(app.cast.statusLine ?? app.cast.notice ?? "")
    .accessibilityIdentifier("nowplaying.cast")
    .sheet(isPresented: $choosingSpeaker) { CastSpeakersSheet() }
    .alert(
      "Can\u{2019}t look for speakers",
      isPresented: .init(
        get: { message != nil }, set: { if !$0 { message = nil } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(message ?? "")
    }
  }
}

/// The AirPlay tile: a real button that opens the system route picker.
private struct AirPlayTile: View {
  @State private var picker = AirPlayPicker.Handle()
  @State private var showFallback = false

  var body: some View {
    Button {
      // Recorded after the press, so UI tests notice when the picker's button can't be found.
      let pressed = picker.present()
      RouteDebug.record(pressed ? "airplay" : "airplay-nobutton")
      if !pressed { showFallback = true }
    } label: {
      ExtraLabel(title: "AirPlay", active: false) {
        Image(systemName: "airplayaudio")
      }
    }
    .buttonStyle(SquishButtonStyle())
    .background {
      AirPlayPicker(handle: picker).allowsHitTesting(false).accessibilityHidden(true)
    }
    .accessibilityLabel("AirPlay")
    .accessibilityHint("Choose speakers")
    .accessibilityIdentifier("nowplaying.airplay")
    .alert("Choose speakers", isPresented: $showFallback) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Open Control Centre and tap the AirPlay button on the music controls.")
    }
  }
}

private struct ExtraLabel<Icon: View>: View {
  let title: String
  let active: Bool
  @ViewBuilder let icon: Icon
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 6) {
      icon.font(.system(size: 19, weight: .semibold)).frame(height: 22)
      Text(title).font(.sans(13, .semibold, .footnote))
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.center)
    }
    .foregroundStyle(active ? palette.surface : palette.ink)
    .frame(maxWidth: .infinity, minHeight: 60)
    .padding(.horizontal, 6)
    .background(RoundedRectangle(cornerRadius: 16).fill(active ? palette.ink : palette.surface))
    .contentShape(RoundedRectangle(cornerRadius: 16))
  }
}

/// The system route picker, kept (fully opaque, laid out, on screen) behind the tile's own fill, so
/// it is never seen and never touched. There is no public API to present the picker, so the
/// tile's real button presses the picker's own button.
private struct AirPlayPicker: UIViewRepresentable {
  /// Reaches the view from the button's action.
  @MainActor final class Handle {
    fileprivate weak var picker: AVRoutePickerView?

    /// Presses the picker's own button. False when there is none (the picker is not on screen).
    @discardableResult func present() -> Bool {
      guard let button = picker.flatMap(Self.button(in:)) else {
        Self.log.error("AirPlay: no button inside the route picker")
        return false
      }
      // Whichever way the button is wired: target-action on touch-up, or a primary action.
      if button.allControlEvents.contains(.touchUpInside) {
        button.sendActions(for: .touchUpInside)
      } else {
        button.performPrimaryAction()
      }
      return true
    }

    private static let log = Logger(subsystem: "MagicWoodsPlayer", category: "airplay")

    private static func button(in view: UIView) -> UIButton? {
      if let button = view as? UIButton { return button }
      for subview in view.subviews {
        if let found = button(in: subview) { return found }
      }
      return nil
    }
  }

  let handle: Handle

  func makeUIView(context: Context) -> AVRoutePickerView {
    let v = AVRoutePickerView()
    v.prioritizesVideoDevices = false
    // The tile draws the icon; this only has to be there.
    v.tintColor = .clear
    v.activeTintColor = .clear
    handle.picker = v
    return v
  }

  func updateUIView(_ uiView: AVRoutePickerView, context: Context) { handle.picker = uiView }
}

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

          Text(np.title)
            .font(.serif(26, .title))
            .foregroundStyle(palette.ink)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 22)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("nowplaying.title")
          Text(np.subtitle)
            .font(.sans(14, .regular, .subheadline))
            .foregroundStyle(secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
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

  private var accent: String? {
    app.engine.current.flatMap { app.catalog.index?.collection(forEpisode: $0.id)?.accentColor }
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

/// The speaker's volume while casting: the same capsule and thumb as the scrubber, with the
/// speaker icon (tap to mute) and a loud icon at the ends. It follows changes made anywhere
/// (the phone's volume buttons, another phone, the speaker) and sends the finger's.
private struct CastVolumeSlider: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.nowPlayingSecondary) private var secondary
  /// True while a finger is down. A gesture state, so it resets when the system cancels the
  /// drag (a call, a sheet, the scene going inactive) as well as when the finger lifts.
  @GestureState private var dragging = false

  var body: some View {
    let volume = app.castVolume
    let device = app.cast.deviceName ?? "speaker"
    HStack(spacing: 4) {
      Button {
        volume.toggleMuted()
      } label: {
        Image(systemName: volume.isMuted ? "speaker.slash.fill" : "speaker.fill")
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(secondary ?? palette.inkSoft)
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(SquishButtonStyle(scale: 0.9))
      .disabled(!volume.traits.supportsMuting)
      .accessibilityLabel(volume.isMuted ? "Unmute" : "Mute")
      .accessibilityIdentifier("nowplaying.mute")

      GeometryReader { geo in
        let w = geo.size.width
        let shown = CGFloat(volume.sliderValue)
        ZStack(alignment: .leading) {
          Capsule().fill(palette.line).frame(height: 8)
          Capsule().fill(palette.ink).frame(width: max(8, w * shown), height: 8)
          Circle()
            .fill(palette.surface)
            .overlay(Circle().strokeBorder(palette.ink, lineWidth: 3))
            .frame(width: 22, height: 22)
            .scaleEffect(volume.isAdjusting ? 1.25 : 1)
            .offset(x: w * shown - 11)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { v in
              volume.setLevel(Float(min(1, max(0, v.location.x / w))))
            }
        )
        .onChange(of: dragging) { _, down in volume.setAdjusting(down) }
        .onDisappear { volume.setAdjusting(false) }
        .animation(.spring(response: 0.25), value: volume.isAdjusting)
      }
      .frame(height: 44)
      .accessibilityElement()
      .accessibilityLabel("Volume on \(device)")
      .accessibilityValue(volume.accessibilityValue)
      .accessibilityAdjustableAction { direction in
        volume.step(up: direction == .increment)
      }
      .accessibilityIdentifier("nowplaying.volume")

      Image(systemName: "speaker.wave.3.fill")
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(secondary ?? palette.inkSoft)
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
          .background(Circle().fill(palette.ink))
          .contentShape(Circle())
      }
      .buttonStyle(SquishButtonStyle(scale: 0.92))
      .accessibilityLabel(playing ? "Pause" : "Play")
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
          Text("Off").tag(-1)
          Text("End of story").tag(0)
          ForEach(SleepTimerMode.minuteOptions, id: \.self) { m in
            Text("\(m) minutes").tag(m)
          }
        }
      } label: {
        ExtraLabel(title: np.sleepIsActive ? np.sleepLabel : "Sleep", active: np.sleepIsActive) {
          Image(systemName: np.sleepIsActive ? "moon.fill" : "moon")
        }
      }
      .accessibilityLabel("Sleep timer")
      .accessibilityValue(np.sleepIsActive ? np.sleepLabel : "Off")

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

  /// The picker's tag: -1 off, 0 end of story, else minutes.
  private var sleepBinding: Binding<Int> {
    Binding(
      get: {
        switch app.engine.sleepTimer.mode {
        case .off: -1
        case .endOfStory: 0
        case .minutes(let m): m
        }
      },
      set: { tag in
        app.audio.setSleepTimer(tag < 0 ? .off : tag == 0 ? .endOfStory : .minutes(tag))
      })
  }

  private var rateBinding: Binding<Float> {
    Binding(get: { app.engine.rate }, set: { app.engine.setRate($0) })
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
      Label("Stop casting", systemImage: "stop.fill")
        .font(.sans(13, .semibold, .footnote))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface).padding(.vertical, 6))
        .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityHint("Stops the speaker. The story stays here, paused.")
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
    .accessibilityValue(app.cast.statusLine ?? "")
    .accessibilityIdentifier("nowplaying.cast")
    .sheet(isPresented: $choosingSpeaker) { CastSpeakersSheet() }
    .alert("Can\u{2019}t look for speakers", isPresented: .init(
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

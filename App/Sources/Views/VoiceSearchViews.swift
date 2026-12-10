import MWPKit
import SwiftUI
import UIKit

/// The round microphone inside the search field: firefly yellow, 52 pt (a small finger's
/// target is wider than the glyph), a berry stop button with pulsing rings while listening.
struct MicButton: View {
  /// Called as the button is tapped, before listening starts (puts the keyboard away).
  var onTap: () -> Void = {}
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  static let size: CGFloat = 52

  /// "Listening" only once the microphone is really live: the UI tests and VoiceOver rely on it.
  private var voiceValue: String {
    switch app.voice.state {
    case .listening: "Listening"
    case .preparing: "Getting ready"
    default: ""
    }
  }

  var body: some View {
    let voice = app.voice
    let active = voice.state.isActive
    Button {
      onTap()
      Task { await voice.toggle() }
    } label: {
      ZStack {
        Circle().fill(active ? palette.berry : palette.firefly)
        Image(systemName: active ? "stop.fill" : "mic.fill")
          .font(.system(size: 22, weight: .bold))
          .foregroundStyle(active ? Color.white : Color(hex: 0x1D1A10))
          .contentTransition(.symbolEffect(.replace))
      }
      .frame(width: Self.size, height: Self.size)
      .background { if active { PulsingRings(color: palette.berry, growth: 0.5).frame(width: Self.size) } }
      .opacity(voice.isEnabled ? 1 : 0.4)
      .contentShape(Circle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.9))
    .disabled(!voice.isEnabled)
    .accessibilityLabel("Search by voice")
    .accessibilityValue(voiceValue)
    .accessibilityHint(
      !voice.isEnabled
        ? "Not available while CarPlay is connected"
        : active ? "Stops listening" : "Say the name of a story")
    .accessibilityIdentifier("search.mic")
    .sensoryFeedback(.impact(weight: .medium), trigger: active)
  }
}

/// Rings growing out of a round button and fading, one after another. With Reduce Motion: one
/// still ring.
struct PulsingRings: View {
  let color: Color
  var period: Double = 1.8
  /// How much bigger a ring gets before it fades (1 = twice the button).
  var growth: Double = 0.95
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      if reduceMotion {
        Circle().stroke(color.opacity(0.35), lineWidth: 3).scaleEffect(1 + growth * 0.4)
      } else {
        TimelineView(.animation) { timeline in
          let time = timeline.date.timeIntervalSinceReferenceDate
          ZStack {
            ForEach(0..<3, id: \.self) { ring in
              let phase = (time / period + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
              Circle()
                .stroke(color.opacity(0.5 * (1 - phase)), lineWidth: 3)
                .scaleEffect(1 + phase * growth)
            }
          }
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Under the field: the big "listening" panel while the microphone is on, or a kind message
/// when voice search can't (a grown-up can fix it in Settings).
struct VoiceStatus: View {
  @Environment(AppContainer.self) private var app

  var body: some View {
    let state = app.voice.state
    Group {
      if state.isActive {
        VoiceListeningPanel(preparing: state == .preparing)
          .transition(.opacity.combined(with: .scale(scale: 0.96)))
      } else if let message = state.message {
        VoiceNotice(message: message, offersSettings: state.offersSettings)
          .transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.25), value: state)
    .padding(.top, state == .idle ? 0 : 14)
  }
}

/// A big firefly microphone in rings, fireflies drifting behind it, and what to do. Tapping
/// anywhere on it stops (the microphone button does too, and is what VoiceOver uses).
private struct VoiceListeningPanel: View {
  let preparing: Bool
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 14) {
      ZStack {
        PulsingRings(color: palette.firefly, period: 2.2).frame(width: 84)
        Circle().fill(palette.fireflyGlow).frame(width: 112, height: 112)
        Circle().fill(palette.firefly).frame(width: 84, height: 84)
        Image(systemName: "mic.fill")
          .font(.system(size: 36, weight: .bold))
          .foregroundStyle(Color(hex: 0x1D1A10))
      }
      .frame(height: 132)
      Text(preparing ? "Getting ready\u{2026}" : "I\u{2019}m listening\u{2026}")
        .font(.serif(24, .title2))
        .foregroundStyle(palette.ink)
      Text("Say the name of a story")
        .font(.sans(17, .regular, .body))
        .foregroundStyle(palette.inkSoft)
        .opacity(preparing ? 0 : 1)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 18)
    .background { Fireflies(count: 12, period: 5) }
    .background(RoundedRectangle(cornerRadius: 28).fill(palette.surface))
    .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(palette.line, lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: 28))
    .contentShape(RoundedRectangle(cornerRadius: 28))
    .onTapGesture { Task { await app.voice.toggle() } }
    // The microphone button says all of this to VoiceOver (and the state is announced).
    .accessibilityHidden(true)
    .accessibilityIdentifier("voice.listening")
  }
}

/// Why voice search isn't listening, in kind words, with Settings for a grown-up when that is
/// what fixes it.
private struct VoiceNotice: View {
  let message: String
  let offersSettings: Bool
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      Image(systemName: "mic.slash.fill")
        .font(.system(size: 22))
        .foregroundStyle(palette.berry)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 8) {
        Text(message)
          .font(.sans(16, .regular, .callout))
          .foregroundStyle(palette.ink)
          .fixedSize(horizontal: false, vertical: true)
        if offersSettings {
          Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) {
              UIApplication.shared.open(url)
            }
          }
          .font(.sans(16, .bold, .callout))
          .foregroundStyle(palette.berry)
          .frame(minHeight: 44, alignment: .leading)
        }
      }
      Spacer(minLength: 0)
      Button {
        app.voice.dismissNotice()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 15, weight: .bold))
          .foregroundStyle(palette.inkSoft)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .padding(.leading, 16)
    .padding(.trailing, 4)
    .padding(.vertical, 6)
    .background(RoundedRectangle(cornerRadius: 20).fill(palette.surface))
    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(palette.line, lineWidth: 1))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("voice.notice")
  }
}

/// Voice results: big covers in a grid, for a child who can't read the list. Tapping a cover
/// plays the story, like a row in the list.
struct VoiceResultsGrid: View {
  let rows: [SearchRow]
  let dismissKeyboard: () -> Void

  private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 16, alignment: .top)]

  var body: some View {
    LazyVGrid(columns: columns, spacing: 20) {
      ForEach(rows) { row in
        VoiceResultTile(row: row, dismissKeyboard: dismissKeyboard)
      }
    }
    .accessibilityIdentifier("search.grid")
  }
}

private struct VoiceResultTile: View {
  let row: SearchRow
  let dismissKeyboard: () -> Void
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      playButton
      if let description = row.description {
        StoryDescriptionView(
          description: description, identifier: "search.description.\(row.id)", onPlay: play)
      }
    }
    // Saved places load as the tile appears, and again when anything changes.
    .task(id: app.modelsVersion) { await app.search.loadPlace(for: row.id) }
  }

  private func play() {
    dismissKeyboard()
    // Playing takes the audio session: the microphone must be put away first.
    Task {
      await app.voice.cancel()
      await app.play(row.id)
    }
  }

  private var playButton: some View {
    Button(action: play) {
      VStack(alignment: .leading, spacing: 8) {
        CoverArtView(url: row.artworkURL, accentHex: row.accentHex)
          .aspectRatio(1, contentMode: .fit)
          .clipShape(RoundedRectangle(cornerRadius: 24))
          .overlay(alignment: .bottomTrailing) {
            Image(systemName: row.isNowPlaying ? "waveform" : "play.fill")
              .font(.system(size: 18, weight: .bold))
              .foregroundStyle(Color(hex: 0x1D1A10))
              .frame(width: 44, height: 44)
              .background(Circle().fill(palette.firefly))
              .padding(8)
              .accessibilityHidden(true)
          }
          .overlay(alignment: .bottom) {
            if row.remainingText != nil {
              ProgressTrack(progress: row.progress)
                .frame(height: 5)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
          }
        Text(row.title)
          .font(.sans(17, .bold, .headline))
          .foregroundStyle(row.isNowPlaying ? palette.berry : palette.ink)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.96))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      [row.title, row.spokenPlace, row.remainingText ?? row.durationText]
        .joined(separator: ", ") + (row.isNowPlaying ? ", Now playing" : "")
    )
    .accessibilityHint("Plays this story")
    .accessibilityAddTraits(row.isNowPlaying ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("search.result.\(row.id)")
  }
}

extension View {
  /// Tells VoiceOver what voice search is doing as it changes: listening, stopped (with how many
  /// stories it found), or why it can't.
  func announcesVoiceSearch(_ app: AppContainer) -> some View {
    modifier(VoiceAnnouncements(app: app))
  }
}

private struct VoiceAnnouncements: ViewModifier {
  let app: AppContainer

  func body(content: Content) -> some View {
    content.onChange(of: app.voice.state) { old, new in
      let text: String?
      switch new {
      case .listening: text = "Listening. Say the name of a story."
      case .idle where old.isActive:
        let found = app.search.rows.count
        text =
          found == 0
          ? "Stopped listening."
          : found == 1 ? "Stopped listening. 1 story found." : "Stopped listening. \(found) stories found."
      default: text = new.message
      }
      if let text, new != .preparing { AccessibilityNotification.Announcement(text).post() }
    }
  }
}

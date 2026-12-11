import MWPKit
import SwiftUI

/// The speaker's volume slider, shared by Now Playing and the volume popup: the same capsule and
/// thumb as the scrubber. It sends the finger's changes and shows everything else's.
struct CastVolumeTrack: View {
  let volume: CastVolumeModel
  /// The VoiceOver label ("Volume on Kitchen speaker").
  let label: String
  let identifier: String
  @Environment(\.palette) private var palette
  /// True while a finger is down. A gesture state, so it resets when the system cancels the
  /// drag (a call, a sheet, the scene going inactive) as well as when the finger lifts.
  @GestureState private var dragging = false
  /// This track's own finger is down (`isAdjusting` is shared with the other slider).
  @State private var ownsDrag = false

  var body: some View {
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
      .onChange(of: dragging) { _, down in
        ownsDrag = down
        volume.setAdjusting(down)
      }
      // Only a drag this track began is ended by it going away: a touch on Now Playing's slider
      // hides the popup's, and must not end the drag that is in progress there.
      .onDisappear { if ownsDrag { volume.setAdjusting(false) } }
      .animation(.spring(response: 0.25), value: volume.isAdjusting)
    }
    .frame(height: 44)
    .accessibilityElement()
    .accessibilityLabel(label)
    .accessibilityValue(volume.accessibilityValue)
    .accessibilityAdjustableAction { direction in
      volume.step(up: direction == .increment)
    }
    .accessibilityIdentifier(identifier)
  }
}

/// The speaker icon beside the slider: tap to mute or unmute.
struct CastMuteButton: View {
  let volume: CastVolumeModel
  let tint: Color
  let identifier: String

  var body: some View {
    Button {
      volume.toggleMuted()
    } label: {
      Image(systemName: volume.isMuted ? "speaker.slash.fill" : "speaker.fill")
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(tint)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(SquishButtonStyle(scale: 0.9))
    .disabled(!volume.traits.supportsMuting)
    .accessibilityLabel(volume.isMuted ? "Unmute" : "Mute")
    .accessibilityIdentifier(identifier)
  }
}

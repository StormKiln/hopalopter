import MWPKit
import SwiftUI
import UIKit

/// The volume popup for the Cast speaker: what a press of the phone's volume buttons shows
/// while casting (the system's own bar shows the phone's volume as usual).
///
/// While the app is in front with a speaker connected (`CastVolumeModel.wantsHardwareButtons`)
/// this holds a window above everything the app shows (sheets included), in the app's own
/// window scene. The window takes a touch only on the popup; a touch anywhere else goes through
/// to the app, and the window's hit test also dismisses the popup for it (`PopupTouchRouter`:
/// no recogniser to install on the app's windows, and nothing that a keyboard or sheet window
/// could be missing). Swiping the popup up dismisses it too.
@MainActor final class CastVolumeHUD {
  private let model: CastVolumeModel
  private let deviceName: @MainActor () -> String?
  private var window: PopupWindow?

  init(model: CastVolumeModel, deviceName: @escaping @MainActor () -> String?) {
    self.model = model
    self.deviceName = deviceName
    // The app's window scene can change (it closes, another becomes the app's window). The
    // HUD lives as long as the app, so the observers are never removed.
    for name in [UIScene.didActivateNotification, UIScene.didDisconnectNotification] {
      _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in
        Task { @MainActor in self?.refresh() }
      }
    }
    observe()
  }

  private func observe() {
    withObservationTracking {
      refresh()
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
  }

  /// Makes the window match the model: there while the app wants the buttons, in the app's
  /// scene, gone otherwise.
  private func refresh() {
    guard model.wantsHardwareButtons, let scene = Self.appScene() else {
      window?.isHidden = true
      window = nil
      return
    }
    if window?.windowScene === scene { return }
    window?.isHidden = true
    let window = PopupWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.backgroundColor = .clear
    window.onOutsideTouch = { [weak model] in model?.hidePopup() }
    let host = UIHostingController(
      rootView: CastVolumePopup(
        model: model, deviceName: deviceName,
        onFrame: { [weak window] in window?.popupFrame = $0 }
      ).providesPalette())
    host.view.backgroundColor = .clear
    window.rootViewController = host
    window.isHidden = false
    self.window = window
  }

  /// The scene that shows the app (`SingleWindow` picks it; a second iPad window is closed),
  /// not just any scene that happens to be active.
  private static func appScene() -> UIWindowScene? {
    guard let primary = WindowRegistry.claims.primary else { return nil }
    return UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.session.persistentIdentifier == primary }
  }
}

/// Takes a touch only on the popup; the rest shows through to whatever is below, and the first
/// sight of each such touch asks for the popup to go.
private final class PopupWindow: UIWindow {
  var onOutsideTouch: () -> Void = {}
  private var router = PopupTouchRouter()

  /// Where the popup is in the window (zero when it isn't showing), set by the view.
  var popupFrame: CGRect {
    get { router.popupFrame }
    set { router.popupFrame = newValue }
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    let touch = event.flatMap { $0.type == .touches ? $0.timestamp : nil }
    switch router.route(at: point, timestamp: touch) {
    case .popup: return super.hitTest(point, with: event)
    case .passThrough: return nil
    case .dismiss:
      onOutsideTouch()
      return nil
    }
  }
}

/// A card at the top of the screen with the speaker's volume: the slider, and mute if the
/// speaker can. It stays while it is touched and goes a few seconds after the last press or
/// touch (the model's timer).
private struct CastVolumePopup: View {
  let model: CastVolumeModel
  let deviceName: @MainActor () -> String?
  /// Where the card is on screen (zero when it isn't), for the window's hit test.
  let onFrame: (CGRect) -> Void
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var typeSize
  /// Which part of the card VoiceOver is on, if any.
  private enum Focus { case mute, slider }
  @AccessibilityFocusState private var focus: Focus?

  var body: some View {
    VStack {
      if model.isPopupVisible {
        card
          .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .animation(.easeInOut(duration: 0.2), value: model.isPopupVisible)
    // VoiceOver can't see a card that comes and goes: when it comes, move VoiceOver onto the
    // slider and say what it is. Later presses don't repeat it.
    .onChange(of: model.isPopupVisible) { _, visible in
      if visible {
        announceAppearance()
      } else {
        focus = nil
      }
    }
    // The card waits for VoiceOver to leave it.
    .onChange(of: focus) { model.setPopupHeld(focus != nil) }
  }

  private func announceAppearance() {
    guard UIAccessibility.isVoiceOverRunning else { return }
    focus = .slider
    let text = "Speaker volume \(model.accessibilityValue), adjustable"
    let announcement = NSMutableAttributedString(string: text)
    // Queued behind the focus change's own speech, not over it.
    announcement.addAttribute(
      .accessibilitySpeechQueueAnnouncement, value: true,
      range: NSRange(location: 0, length: announcement.length))
    UIAccessibility.post(notification: .announcement, argument: announcement)
  }

  private var track: some View {
    CastVolumeTrack(
      volume: model, label: "Volume on \(deviceName() ?? "speaker")",
      identifier: "castvolume.slider"
    )
    .accessibilityFocused($focus, equals: .slider)
  }

  private var mute: some View {
    Group {
      if model.traits.supportsMuting {
        CastMuteButton(volume: model, tint: palette.ink, identifier: "castvolume.mute")
          .accessibilityFocused($focus, equals: .mute)
      } else {
        Image(systemName: "speaker.fill")
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(palette.ink)
          .frame(width: 44, height: 44)
          .accessibilityHidden(true)
      }
    }
  }

  private var percent: some View {
    Text("\(model.percent)")
      .font(.sans(15, .semibold, .callout))
      .monospacedDigit()
      .foregroundStyle(palette.ink)
      .frame(minWidth: 30, alignment: .trailing)
      .accessibilityHidden(true)  // the slider says it
  }

  private var card: some View {
    Group {
      if typeSize.isAccessibilitySize {
        // The largest sizes: the slider gets the whole width, the controls go below it.
        VStack(spacing: 4) {
          track
          HStack {
            mute
            Spacer(minLength: 8)
            percent
          }
        }
      } else {
        HStack(spacing: 4) {
          mute
          track
          percent
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
    .frame(maxWidth: 420)
    .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(palette.surface))
    .overlay(
      RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(
        palette.line, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    .onGeometryChange(for: CGRect.self) {
      $0.frame(in: .global)
    } action: {
      onFrame($0)
    }
    .onDisappear { onFrame(.zero) }
    .padding(.horizontal, 16)
    .padding(.top, 8)
    // A swipe up on the card (not on the slider, which keeps its own drag) dismisses it.
    .gesture(
      DragGesture(minimumDistance: 12)
        .onChanged { _ in model.keepPopup() }
        .onEnded { if $0.translation.height < -24 { model.hidePopup() } }
    )
    .accessibilityElement(children: .contain)
    .accessibilityAction(.escape) { model.hidePopup() }
  }
}

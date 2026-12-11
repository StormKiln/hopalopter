import MWPKit
import SwiftUI
import UIKit

/// The volume popup for the Cast speaker: what a press of the phone's volume buttons shows
/// while casting (the system's own bar shows the phone's volume as usual).
///
/// While the app is in front with a speaker connected (`CastVolumeModel.wantsHardwareButtons`)
/// this holds a window above everything the app shows (sheets included). The window takes a
/// touch only on the popup itself: everything else goes through to the app. A tap anywhere
/// outside the popup also dismisses it (a recogniser on the app's own windows that doesn't
/// interfere with the tap), and so does swiping the popup up.
@MainActor final class CastVolumeHUD {
  private let model: CastVolumeModel
  private let deviceName: @MainActor () -> String?
  private var window: PopupWindow?
  private let outsideTap = OutsideTap()
  private var tappedWindows: [UIWindow] = []

  init(model: CastVolumeModel, deviceName: @escaping @MainActor () -> String?) {
    self.model = model
    self.deviceName = deviceName
    outsideTap.onTap = { [weak model] in model?.hidePopup() }
    observe()
  }

  private func observe() {
    withObservationTracking {
      update(show: model.wantsHardwareButtons, popupVisible: model.isPopupVisible)
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
  }

  private func update(show: Bool, popupVisible: Bool) {
    if !show {
      stopListeningForOutsideTaps()
      window?.isHidden = true
      window = nil
      return
    }
    if window == nil, let scene = Self.activeScene() {
      let window = PopupWindow(windowScene: scene)
      window.windowLevel = .alert + 1
      window.backgroundColor = .clear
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
    if popupVisible { listenForOutsideTaps() } else { stopListeningForOutsideTaps() }
  }

  /// A tap recogniser on the app's windows, other than ours: it sees every touch there without
  /// taking it from the app (`cancelsTouchesInView` off, recognises alongside everything).
  private func listenForOutsideTaps() {
    guard tappedWindows.isEmpty, let scene = window?.windowScene else { return }
    tappedWindows = scene.windows.filter { $0 !== window }
    for other in tappedWindows { other.addGestureRecognizer(outsideTap.recognizer) }
  }

  private func stopListeningForOutsideTaps() {
    for other in tappedWindows { other.removeGestureRecognizer(outsideTap.recognizer) }
    tappedWindows = []
  }

  private static func activeScene() -> UIWindowScene? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
  }
}

/// Takes a touch only on the popup (`popupFrame`, set by the view); the rest shows through to
/// whatever is below.
private final class PopupWindow: UIWindow {
  var popupFrame: CGRect = .zero

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard popupFrame.contains(point) else { return nil }
    return super.hitTest(point, with: event)
  }
}

/// Sees taps on the app's windows without interfering with them.
@MainActor private final class OutsideTap: NSObject, UIGestureRecognizerDelegate {
  var onTap: () -> Void = {}
  private(set) lazy var recognizer: UITapGestureRecognizer = {
    let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    tap.cancelsTouchesInView = false
    tap.delaysTouchesBegan = false
    tap.delaysTouchesEnded = false
    tap.delegate = self
    return tap
  }()

  @objc private func tapped() { onTap() }

  nonisolated func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
  ) -> Bool { true }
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
    // VoiceOver can't see a card that comes and goes: say the volume on each press.
    .onChange(of: model.popupToken) {
      UIAccessibility.post(notification: .announcement, argument: model.accessibilityValue)
    }
  }

  private var track: some View {
    CastVolumeTrack(
      volume: model, label: "Volume on \(deviceName() ?? "speaker")",
      identifier: "castvolume.slider")
  }

  private var mute: some View {
    Group {
      if model.traits.supportsMuting {
        CastMuteButton(volume: model, tint: palette.ink, identifier: "castvolume.mute")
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

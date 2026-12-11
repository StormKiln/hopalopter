import MWPKit
import MediaPlayer
import SwiftUI
import UIKit

/// The volume popup for the Cast speaker, and the hardware buttons' stand-in for the system's
/// volume bar.
///
/// While the app is in front with a speaker connected (`CastVolumeModel.wantsHardwareButtons`)
/// the Cast SDK turns the phone's volume buttons into steps on the speaker. The system would
/// still draw its own bar for the phone's volume, so a hidden `MPVolumeView` keeps that bar away
/// (the usual way: the system doesn't show its bar while one is in the app's windows), and this
/// draws the speaker's volume instead, over everything the app shows (sheets included) in a
/// window that never takes a touch.
@MainActor final class CastVolumeHUD {
  private let model: CastVolumeModel
  private var window: PassthroughWindow?

  init(model: CastVolumeModel) {
    self.model = model
    observe()
  }

  private func observe() {
    withObservationTracking {
      update(show: model.wantsHardwareButtons)
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
  }

  private func update(show: Bool) {
    if !show {
      window?.isHidden = true
      window = nil
      return
    }
    guard window == nil, let scene = Self.activeScene() else { return }
    let window = PassthroughWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.backgroundColor = .clear
    let host = UIHostingController(rootView: CastVolumePopup(model: model).providesPalette())
    host.view.backgroundColor = .clear
    // Out of sight but in the window, and not hidden: that is what keeps the system's own
    // volume bar from showing.
    let suppressor = MPVolumeView(frame: CGRect(x: -3000, y: -3000, width: 1, height: 1))
    suppressor.alpha = 0.01
    suppressor.isUserInteractionEnabled = false
    suppressor.isAccessibilityElement = false
    suppressor.accessibilityElementsHidden = true
    host.view.addSubview(suppressor)
    window.rootViewController = host
    window.isHidden = false
    self.window = window
  }

  private static func activeScene() -> UIWindowScene? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
  }
}

/// Shows through to whatever is below: no touch ever lands on it.
private final class PassthroughWindow: UIWindow {
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// A pill at the top of the screen with the speaker's volume, for about two seconds after it
/// changes.
private struct CastVolumePopup: View {
  let model: CastVolumeModel
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack {
      if model.isPopupVisible {
        pill
          .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .animation(.easeInOut(duration: 0.2), value: model.isPopupVisible)
    .task(id: model.popupToken) {
      guard model.isPopupVisible else { return }
      let token = model.popupToken
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      model.hidePopup(token: token)
    }
    // VoiceOver can't see a pill that comes and goes: say the new volume.
    .onChange(of: model.popupToken) {
      UIAccessibility.post(notification: .announcement, argument: model.accessibilityValue)
    }
  }

  private var pill: some View {
    HStack(spacing: 12) {
      Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(palette.ink)
        .frame(width: 26)
      ZStack(alignment: .leading) {
        Capsule().fill(palette.line)
        GeometryReader { geo in
          Capsule().fill(palette.ink)
            .frame(width: max(8, geo.size.width * CGFloat(model.sliderValue)))
        }
      }
      .frame(width: 140, height: 8)
      Text("\(model.percent)")
        .font(.sans(15, .semibold, .callout))
        .monospacedDigit()
        .foregroundStyle(palette.ink)
        .frame(minWidth: 30, alignment: .trailing)
    }
    .padding(.horizontal, 18)
    .frame(minHeight: 48)
    .background(Capsule().fill(palette.surface))
    .overlay(Capsule().strokeBorder(palette.line, lineWidth: 1))
    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    .padding(.top, 8)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Speaker volume")
    .accessibilityValue(model.accessibilityValue)
  }
}

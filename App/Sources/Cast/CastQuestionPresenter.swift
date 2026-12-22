import MWPKit
import UIKit

/// Shows `CastSessionModel.question` as an alert over whatever is on screen: a tap on Play (or on a
/// story) while the speaker that was casting can't be followed. The tap then plays where the
/// answer says, or not at all. UIKit from the topmost screen, because the tap can come from any
/// of them (the tabs, Now Playing, the Start bedtime sheet) and a SwiftUI alert only shows on a
/// view that presents nothing else.
@MainActor final class CastQuestionPresenter {
  private let model: CastSessionModel
  private weak var alert: UIAlertController?
  private var presenting: Task<Void, Never>?

  /// "phone" or "iPad", as the buttons call this device.
  static var deviceWord: String {
    UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "phone"
  }

  init(model: CastSessionModel) {
    self.model = model
    watch()
  }

  private func watch() {
    withObservationTracking {
      _ = model.question
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.watch()  // re-arm first, so no change is missed
        self.update()
      }
    }
  }

  private func update() {
    presenting?.cancel()
    presenting = nil
    guard let question = model.question else {
      alert?.dismiss(animated: true)  // answered, or the app went away
      return
    }
    guard alert == nil else { return }
    presenting = Task { [weak self] in
      // A sheet may be on its way in or out: wait for it, but never leave the tap waiting.
      for _ in 0..<20 {
        if let top = Self.topmost() {
          self?.present(question, on: top)
          return
        }
        try? await Task.sleep(for: .milliseconds(150))
        if Task.isCancelled { return }
      }
      self?.model.answer(.cancel)
    }
  }

  private func present(_ question: CastSessionModel.Question, on top: UIViewController) {
    let replaces = question.reconnectTo != nil && question.reconnectReplaces
    let alert = UIAlertController(
      title: question.text,
      message: replaces ? "Reconnecting replaces anything else playing there." : nil,
      preferredStyle: .alert)
    if let speaker = question.reconnectTo {
      alert.addAction(
        UIAlertAction(title: "Reconnect to \(speaker)", style: .default) { [model] _ in
          model.answer(.reconnect)
        })
    }
    alert.addAction(
      UIAlertAction(title: "Play on this \(Self.deviceWord)", style: .default) { [model] _ in
        model.answer(.playHere)
      })
    alert.addAction(
      UIAlertAction(title: "Not now", style: .cancel) { [model] _ in model.answer(.cancel) })
    self.alert = alert
    top.present(alert, animated: true)
  }

  /// The frontmost screen, nil while one is coming or going.
  private static func topmost() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    guard
      var top = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow?
        .rootViewController
    else { return nil }
    while let next = top.presentedViewController { top = next }
    return top.isBeingPresented || top.isBeingDismissed ? nil : top
  }
}

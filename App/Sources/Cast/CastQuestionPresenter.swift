import MWPKit
import UIKit

/// Shows `CastSessionModel.question` as an alert over whatever is on screen: a tap on Play (or on a
/// story) while the speaker that was casting can't be followed. The tap then plays where the
/// answer says, or not at all. UIKit from the topmost screen, because the tap can come from any
/// of them (the tabs, Now Playing, the Start bedtime sheet) and a SwiftUI alert only shows on a
/// view that presents nothing else.
@MainActor final class CastQuestionPresenter {
  private let model: CastSessionModel
  private weak var alert: QuestionAlert?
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
    guard alert?.questionID != model.question?.id || model.question == nil else { return }
    presenting?.cancel()
    presenting = nil
    // Answered, or out of date.
    alert?.isSettled = true
    alert?.dismiss(animated: true)
    alert = nil
    guard let question = model.question else { return }
    presenting = Task { [weak self] in
      // A sheet may be on its way in or out: wait for it, but never leave the tap waiting.
      for _ in 0..<20 {
        if let top = Self.topmost(), self?.present(question, on: top) == true { return }
        try? await Task.sleep(for: .milliseconds(150))
        if Task.isCancelled { return }
      }
      self?.answer(.cancel, to: question.id)
    }
  }

  private func answer(_ answer: CastSessionModel.Answer, to id: Int) {
    alert?.isSettled = true
    // A tap on an alert that is already out of date answers nothing.
    if model.question?.id == id { model.answer(answer) }
  }

  /// False if UIKit refused (the screen is busy with another one).
  private func present(_ question: CastSessionModel.Question, on top: UIViewController) -> Bool {
    let replaces = question.reconnectTo != nil && question.reconnectReplaces
    let alert = QuestionAlert(
      title: question.text,
      message: replaces ? "Reconnecting replaces anything else playing there." : nil,
      preferredStyle: .alert)
    alert.questionID = question.id
    alert.onGone = { [weak self] in self?.answer(.cancel, to: question.id) }
    func add(
      _ title: String, _ style: UIAlertAction.Style, _ choice: CastSessionModel.Answer
    ) {
      alert.addAction(
        UIAlertAction(title: title, style: style) { [weak self] _ in
          self?.answer(choice, to: question.id)
        })
    }
    if let speaker = question.reconnectTo { add("Reconnect to \(speaker)", .default, .reconnect) }
    add("Play on this \(Self.deviceWord)", .default, .playHere)
    add("Not now", .cancel, .cancel)
    top.present(alert, animated: true)
    guard alert.presentingViewController != nil else { return false }
    self.alert = alert
    return true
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

/// Says when it went away without an answer (the sheet under it was closed).
private final class QuestionAlert: UIAlertController {
  var questionID = 0
  var isSettled = false
  var onGone: (() -> Void)?

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    // Kept until then: nobody else holds an alert that has gone. Looked at after the tapped
    // action, which UIKit runs once the alert is gone, and after whatever closed it is done.
    DispatchQueue.main.async { [self] in
      if !isSettled, viewIfLoaded?.window == nil { onGone?() }
    }
  }
}

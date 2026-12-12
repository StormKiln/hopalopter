import MWPKit
import SwiftUI
import UIKit

/// The grown-up check, for any screen that guards something behind it (Family today; kid mode
/// and bedtime control locking next). Each guarded thing owns its own `GrownUpGate` (the rules,
/// in MWPKit), so unlocking one never unlocks another.
///
/// `.grownUpHold($gate, copy:, onUnlocked:)` goes on the screen's content and carries the check;
/// the hold itself also needs a target inside it (`GrownUpCard`, or a view with
/// `grownUpHoldTarget()`), or the screen gets only the VoiceOver action:
/// - A press held for the gate's `holdDuration` on the card (or lock corner) unlocks. Only that
///   view takes the press, never the page: a press-and-hold gesture on a scroll view's content
///   stopped Family scrolling. The modifier itself attaches no gesture.
/// - For VoiceOver and Switch Control, an "Unlock changes" action that asks to confirm, so one
///   stray double-tap by a child can't unlock.
/// - "Changes unlocked" / "Changes locked" announced when the gate opens or locks.
/// - The gate locks itself when its unlock runs out, so the screen, the card and the
///   announcement change at that moment.
/// - `onUnlocked` runs when it goes from locked to unlocked (a hold or the confirmed action),
///   for one-shot uses such as leaving kid mode.
///
/// It publishes the hold in `\.grownUpHold` (when the press began, and the copy). `GrownUpCard`
/// is one way to show the state; a screen with its own look can read the environment, make its
/// view the target with `grownUpHoldTarget()` and draw `GrownUpProgressLine` or its own progress.
struct GrownUpCopy {
  var lockedTitle: String
  var unlockedTitle: String
  var lockedHint: String
  var unlockedHint: String
  var lockButton: String
  var actionName: String
  var confirmTitle: String
  var confirmMessage: String
  var confirmButton: String
  var unlockedAnnouncement: String
  var lockedAnnouncement: String

  init(
    lockedTitle: String = "For grown-ups", unlockedTitle: String = "Changes unlocked",
    lockedHint: String, unlockedHint: String, lockButton: String = "Lock",
    actionName: String = "Unlock changes", confirmTitle: String = "Unlock changes?",
    confirmMessage: String, confirmButton: String = "Unlock",
    unlockedAnnouncement: String = "Changes unlocked", lockedAnnouncement: String = "Changes locked"
  ) {
    self.lockedTitle = lockedTitle
    self.unlockedTitle = unlockedTitle
    self.lockedHint = lockedHint
    self.unlockedHint = unlockedHint
    self.lockButton = lockButton
    self.actionName = actionName
    self.confirmTitle = confirmTitle
    self.confirmMessage = confirmMessage
    self.confirmButton = confirmButton
    self.unlockedAnnouncement = unlockedAnnouncement
    self.lockedAnnouncement = lockedAnnouncement
  }

  /// The copy for guarding changes, with the gate's own durations in the sentences.
  init(changesGuardedBy gate: GrownUpGate) {
    let window = GrownUpGate.spoken(gate.unlockWindow)
    self.init(
      lockedHint:
        "Press and hold here for \(GrownUpGate.spoken(gate.holdDuration)) to make changes.",
      unlockedHint: "Editing locks again after \(window).",
      confirmMessage: "Only a grown-up should do this. It stays unlocked for \(window).")
  }
}

/// What `.grownUpHold` publishes to the views inside it.
struct GrownUpHoldState {
  /// When the press being held began; nil when none is.
  var pressStart: Date?
  var copy: GrownUpCopy
  /// How long the press must be held.
  var holdDuration: TimeInterval
  /// Asks to unlock the way VoiceOver and Switch Control do: opens the confirmation. A card
  /// offers it as its own action.
  var requestUnlock: @MainActor () -> Void
  /// The hold target reports a finger going down (true) or ending, lifted or turned into a
  /// scroll (false). Only `grownUpHoldTarget()` calls these.
  var setPressing: @MainActor (Bool) -> Void
  /// The press was held for the full duration.
  var completeHold: @MainActor () -> Void
}

private struct GrownUpHoldKey: EnvironmentKey {
  static let defaultValue: GrownUpHoldState? = nil
}

extension EnvironmentValues {
  var grownUpHold: GrownUpHoldState? {
    get { self[GrownUpHoldKey.self] }
    set { self[GrownUpHoldKey.self] = newValue }
  }
}

extension View {
  /// Makes this view the thing a grown-up presses and holds for the nearest `.grownUpHold`. Small
  /// on purpose (the card, the lock corner): never the page, whose scrolling a press-and-hold
  /// gesture on it would take. `GrownUpCard` and the kid lock corner apply it themselves.
  func grownUpHoldTarget() -> some View {
    modifier(GrownUpHoldTarget(fingers: nil))
  }

  /// The same target for a hold that takes `fingers` fingers together (kid mode's exit: two, so a
  /// child gripping the phone or copying a parent with one finger does not leave). SwiftUI has no
  /// multi-touch long press, and `UILongPressGestureRecognizer` wants every finger down together,
  /// so `GrownUpHoldRecognizer` (fingers may land at any time) over the view reports to the same
  /// hooks (`setPressing`, `completeHold`): the progress line, the gate, the announcements
  /// and `onUnlocked` are the shared check's. Fewer fingers than that, lifting one early or
  /// drifting too far does nothing and shows no progress. The view needs a frame the fingers fit.
  func grownUpHoldTarget(fingers: Int) -> some View {
    modifier(GrownUpHoldTarget(fingers: fingers))
  }

  /// The grown-up check for this content (see above). `copy` defaults to the changes wording.
  func grownUpHold(
    _ gate: Binding<GrownUpGate>, copy: GrownUpCopy? = nil, onUnlocked: (() -> Void)? = nil
  ) -> some View {
    modifier(GrownUpHold(gate: gate, copy: copy, onUnlocked: onUnlocked))
  }
}

/// With Reduce Motion the unlock and lock fade quickly instead of springing.
private func grownUpAnimation(reduceMotion: Bool) -> Animation {
  reduceMotion ? .easeInOut(duration: 0.2) : .spring
}

private struct GrownUpHold: ViewModifier {
  @Binding var gate: GrownUpGate
  let copy: GrownUpCopy?
  let onUnlocked: (() -> Void)?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var pressStart: Date?
  @State private var confirming = false

  func body(content: Content) -> some View {
    let copy = copy ?? GrownUpCopy(changesGuardedBy: gate)
    content
      .environment(
        \.grownUpHold,
        GrownUpHoldState(
          pressStart: pressStart, copy: copy, holdDuration: gate.holdDuration,
          requestUnlock: { confirming = true },
          setPressing: { pressing in
            if pressing {
              pressStart = Date()  // a fresh start each press, never a stale one
            } else {
              pressStart = nil
            }
          },
          completeHold: { unlock() })
      )
      // The action on a container, as the old banner had it, so it is offered wherever the
      // modifier is used. (Bare actions on a plain stack made the Search screen's accessibility
      // audit report "Potentially inaccessible text" here; as a container it stays clean.) A
      // container's actions may not reach its children, so `GrownUpCard` offers it too.
      .accessibilityElement(children: .contain)
      .accessibilityActions {
        if !gate.isUnlocked() {
          Button(copy.actionName) { confirming = true }
        }
      }
      .confirmationDialog(copy.confirmTitle, isPresented: $confirming, titleVisibility: .visible) {
        Button(copy.confirmButton) { unlock() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(copy.confirmMessage)
      }
      // Expiry is a state change: lock at the instant it comes, so what the gate guards, the
      // card and the announcement all change together. (`isUnlocked` checks the clock too, as a
      // backstop.)
      .task(id: gate) {
        guard let end = gate.expiry else { return }
        do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
        guard gate.expiry == end else { return }
        withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) { gate.lock() }
      }
      .onChange(of: gate) { old, new in
        let was = old.isUnlocked()
        let now = new.isUnlocked()
        guard was != now else { return }
        AccessibilityNotification.Announcement(
          now ? copy.unlockedAnnouncement : copy.lockedAnnouncement
        ).post()
      }
  }

  private func unlock() {
    let wasLocked = !gate.isUnlocked()
    withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) { gate.unlock() }
    // Holding again while unlocked only extends the window.
    if wasLocked { onUnlocked?() }
  }
}

/// The press-and-hold itself, on the view that shows the check. One finger (`fingers` nil) is
/// `onLongPressGesture` rather than a `LongPressGesture` run alongside others: a finger that moves
/// past `maximumDistance` ends the press, so a swipe that starts here scrolls the page instead of
/// being held back by it. More fingers are `MultiFingerHold`.
private struct GrownUpHoldTarget: ViewModifier {
  let fingers: Int?
  @Environment(\.grownUpHold) private var hold

  func body(content: Content) -> some View {
    if let hold {
      let gesture = GrownUpHoldGesture(fingers: fingers ?? 1, duration: hold.holdDuration)
      if fingers == nil {
        content.onLongPressGesture(
          minimumDuration: gesture.minimumDuration, maximumDistance: gesture.allowableMovement,
          perform: hold.completeHold, onPressingChanged: hold.setPressing)
      } else {
        content.overlay {
          MultiFingerHold(
            gesture: gesture, setPressing: hold.setPressing, completeHold: hold.completeHold)
        }
      }
    } else {
      content
    }
  }
}

/// The recognizer for a hold of several fingers, a thin adapter over `GrownUpHoldTracker` (which
/// holds every decision, and is unit tested). Not a `UILongPressGestureRecognizer`: that needs
/// every finger down within a fraction of a second of the first (a parent's two fingers land
/// 100 ms or more apart and it never began). This one forwards touches to the tracker whenever
/// they come and maps what it says:
/// - `.pressing`: report pressing for the progress line and start the clock (`Task.sleep`);
/// - `.failed`: clear pressing and fail the recognizer;
/// - `.completed` (the clock asked the tracker after the duration): the recognizer ends, and
///   the action runs once with pressing already cleared.
@MainActor
final class GrownUpHoldRecognizer: UIGestureRecognizer {
  /// True when all the fingers are down, false when that ends.
  var onPressingChanged: ((Bool) -> Void)?
  private var tracker = GrownUpHoldTracker(gesture: GrownUpHoldGesture(duration: 2))
  private var clock: Task<Void, Never>?
  private var pressing = false

  /// The recognizer for `gesture`: its fingers, duration and allowable movement.
  static func make(
    _ gesture: GrownUpHoldGesture, target: Any?, action: Selector?
  ) -> GrownUpHoldRecognizer {
    let recognizer = GrownUpHoldRecognizer(target: target, action: action)
    recognizer.tracker = GrownUpHoldTracker(gesture: gesture)
    return recognizer
  }

  /// Ends the press, for the completed hold (the fingers are still down).
  func endPress() { setPressing(false) }

  private func setPressing(_ value: Bool) {
    guard value != pressing else { return }
    pressing = value
    onPressingChanged?(value)
  }

  private func stopClock() {
    clock?.cancel()
    clock = nil
  }

  private func startClock() {
    guard clock == nil else { return }
    let duration = tracker.gesture.minimumDuration
    clock = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(duration)) } catch { return }
      guard let self else { return }
      self.clock = nil
      self.apply(self.tracker.tick(time: ProcessInfo.processInfo.systemUptime))
    }
  }

  /// Maps the tracker's phase onto the recognizer, pressing and the clock.
  private func apply(_ phase: GrownUpHoldTracker.Phase) {
    guard state == .possible else { return }
    switch phase {
    case .waiting: break
    case .pressing:
      setPressing(true)
      startClock()
    case .failed:
      stopClock()
      setPressing(false)
      state = .failed
    case .completed:
      stopClock()
      state = .ended
    }
  }

  // `touch.timestamp` and `systemUptime` share a clock, which the tracker only differences.
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches {
      apply(
        tracker.touchDown(
          id: ObjectIdentifier(touch).hashValue, at: touch.location(in: nil),
          time: touch.timestamp))
    }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches {
      apply(
        tracker.touchMoved(
          id: ObjectIdentifier(touch).hashValue, to: touch.location(in: nil),
          time: touch.timestamp))
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    for touch in touches {
      apply(tracker.touchUp(id: ObjectIdentifier(touch).hashValue, time: touch.timestamp))
    }
    // After the hold completed the tracker stays completed; release only clears the display.
    stopClock()
    setPressing(false)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    apply(tracker.cancelled())
    stopClock()
    setPressing(false)
  }

  override func reset() {
    stopClock()
    setPressing(false)
    tracker = GrownUpHoldTracker(gesture: tracker.gesture)
  }
}

/// A clear view over the target that holds a `GrownUpHoldRecognizer`. VoiceOver skips it (the
/// target has its own element and action).
private struct MultiFingerHold: UIViewRepresentable {
  let gesture: GrownUpHoldGesture
  let setPressing: @MainActor (Bool) -> Void
  let completeHold: @MainActor () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.backgroundColor = .clear
    view.isAccessibilityElement = false
    let recognizer = GrownUpHoldRecognizer.make(
      gesture, target: context.coordinator, action: #selector(Coordinator.held(_:)))
    recognizer.onPressingChanged = { [coordinator = context.coordinator] in
      coordinator.setPressing($0)
    }
    view.addGestureRecognizer(recognizer)
    return view
  }

  func updateUIView(_ view: UIView, context: Context) {
    // The hooks are rebuilt with the view's state each time; the recognizer keeps the latest.
    context.coordinator.setPressing = setPressing
    context.coordinator.completeHold = completeHold
  }

  @MainActor final class Coordinator: NSObject {
    var setPressing: @MainActor (Bool) -> Void = { _ in }
    var completeHold: @MainActor () -> Void = {}

    @objc func held(_ recognizer: GrownUpHoldRecognizer) {
      // Called once, when the hold has gone on long enough.
      guard recognizer.state == .ended else { return }
      recognizer.endPress()
      completeHold()
    }
  }
}

/// The lock card: locked or unlocked, its wording, and Lock. It is what a grown-up holds; the
/// hold's rules, the VoiceOver action and the announcements belong to `.grownUpHold` on the
/// content around it.
/// It watches the clock itself while an unlock is running down, so it needs nothing from its
/// parent.
struct GrownUpCard: View {
  @Binding var gate: GrownUpGate
  @Environment(\.grownUpHold) private var hold

  var body: some View {
    TimelineView(.animation(minimumInterval: 1, paused: !gate.expires())) { _ in
      GrownUpCardContent(
        gate: $gate, unlocked: gate.isUnlocked(),
        copy: hold?.copy ?? GrownUpCopy(changesGuardedBy: gate), pressStart: hold?.pressStart,
        requestUnlock: hold?.requestUnlock)
    }
  }
}

private struct GrownUpCardContent: View {
  @Binding var gate: GrownUpGate
  let unlocked: Bool
  let copy: GrownUpCopy
  let pressStart: Date?
  let requestUnlock: (@MainActor () -> Void)?
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: unlocked ? "lock.open.fill" : "lock.fill")
        .font(.system(size: 22, weight: .semibold))
        .foregroundStyle(unlocked ? palette.firefly : palette.inkSoft)
        .frame(width: 40)
        .contentTransition(.symbolEffect(.replace))
      VStack(alignment: .leading, spacing: 2) {
        Text(unlocked ? copy.unlockedTitle : copy.lockedTitle)
          .font(.sans(17, .bold, .headline))
          .foregroundStyle(palette.ink)
        Text(unlocked ? copy.unlockedHint : copy.lockedHint)
          .font(.sans(14, .regular, .subheadline))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      if unlocked {
        Button {
          withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) { gate.lock() }
        } label: {
          // The whole pill is the button (its modifiers used to sit outside it, so only the word
          // "Lock" took a tap and the accessibility audit called the hit area too small).
          Text(copy.lockButton)
            .font(.sans(15, .semibold, .subheadline))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 14)
            .frame(minWidth: 44, minHeight: 44)
            .background(Capsule().fill(palette.surface2))
            .contentShape(Capsule())
        }
      }
    }
    .padding(16)
    .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
    .overlay {
      if let pressStart, !unlocked {
        GrownUpProgressLine(start: pressStart, gate: gate)
          .clipShape(RoundedRectangle(cornerRadius: 24))
      }
    }
    .grownUpHoldTarget()
    .sensoryFeedback(.success, trigger: unlocked) { _, now in now }
    // Locked, the card is one element VoiceOver can land on; unlocked, its Lock button must stay
    // reachable.
    .accessibilityElement(children: unlocked ? .contain : .combine)
    .accessibilityActions {
      if !unlocked, let requestUnlock {
        Button(copy.actionName, action: requestUnlock)
      }
    }
  }
}

/// A line along the bottom edge of whatever it overlays that fills as a hold nears its end. It
/// shows only while the gate is locked and after `GrownUpGate.progressDelay`, so a tap or the
/// start of a scroll doesn't flash it. With Reduce Motion it moves in steps rather than
/// continuously.
struct GrownUpProgressLine: View {
  let start: Date
  let gate: GrownUpGate
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: reduceMotion ? 0.5 : nil)) { context in
      let held = context.date.timeIntervalSince(start)
      if gate.showsProgress(heldFor: held), !gate.isUnlocked() {
        GeometryReader { geometry in
          VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 0) {
              Rectangle().fill(palette.firefly)
                .frame(width: geometry.size.width * gate.holdProgress(heldFor: held))
              Spacer(minLength: 0)
            }
            .frame(height: 4)
          }
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

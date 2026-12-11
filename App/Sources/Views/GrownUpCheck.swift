import MWPKit
import SwiftUI

/// The grown-up check, for any screen that guards changes behind it (Family today; kid mode and
/// bedtime control locking next). Two pieces share one `GrownUpGate` (the rules, in MWPKit):
///
/// - `.grownUpHold($gate)` goes on the screen's content. A press held for the gate's
///   `holdDuration` anywhere on it unlocks. It runs beside the content's own buttons and
///   scrolling, which still work.
/// - `GrownUpCard` goes somewhere inside that content. It shows locked or unlocked, the hold's
///   progress, a Lock button, and the alternative for VoiceOver and Switch Control: an
///   "Unlock changes" action that asks to confirm, so one stray double-tap can't unlock.
///
/// The card reads `unlocked` from its parent, which already redraws on a timeline to catch expiry.
struct GrownUpCopy {
  var lockedTitle = "For grown-ups"
  var unlockedTitle = "Changes unlocked"
  var lockedHint: String
  var unlockedHint: String
  var lockButton = "Lock"
  var actionName = "Unlock changes"
  var confirmTitle = "Unlock changes?"
  var confirmMessage: String
  var confirmButton = "Unlock"

  /// The copy for guarding changes, with the gate's own durations in the sentences.
  init(changesGuardedBy gate: GrownUpGate) {
    let window = GrownUpGate.spoken(gate.unlockWindow)
    lockedHint = "Press and hold here for \(GrownUpGate.spoken(gate.holdDuration)) to make changes."
    unlockedHint = "Editing locks again after \(window)."
    confirmMessage = "Only a grown-up should do this. It stays unlocked for \(window)."
  }
}

private struct GrownUpHoldStartKey: EnvironmentKey {
  static let defaultValue: Date? = nil
}

extension EnvironmentValues {
  /// When the press being held for the grown-up check began; nil when none is.
  fileprivate var grownUpHoldStart: Date? {
    get { self[GrownUpHoldStartKey.self] }
    set { self[GrownUpHoldStartKey.self] = newValue }
  }
}

extension View {
  /// Unlocks `gate` when the content is pressed and held for its `holdDuration`.
  func grownUpHold(_ gate: Binding<GrownUpGate>) -> some View {
    modifier(GrownUpHold(gate: gate))
  }
}

/// With Reduce Motion the unlock and lock fade quickly instead of springing.
private func grownUpAnimation(reduceMotion: Bool) -> Animation {
  reduceMotion ? .easeInOut(duration: 0.2) : .spring
}

private struct GrownUpHold: ViewModifier {
  @Binding var gate: GrownUpGate
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @GestureState private var pressStart: Date?

  func body(content: Content) -> some View {
    content
      .environment(\.grownUpHoldStart, pressStart)
      .simultaneousGesture(
        LongPressGesture(minimumDuration: gate.holdDuration)
          .updating($pressStart) { _, start, _ in
            if start == nil { start = Date() }
          }
          .onEnded { _ in
            // The gesture only ends this way once the press has been held the full time.
            withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) {
              gate.release(heldFor: gate.holdDuration, at: Date())
            }
          }
      )
  }
}

struct GrownUpCard: View {
  @Binding var gate: GrownUpGate
  let unlocked: Bool
  private let copy: GrownUpCopy
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.grownUpHoldStart) private var holdStart
  @State private var confirming = false

  init(gate: Binding<GrownUpGate>, unlocked: Bool, copy: GrownUpCopy? = nil) {
    _gate = gate
    self.unlocked = unlocked
    self.copy = copy ?? GrownUpCopy(changesGuardedBy: gate.wrappedValue)
  }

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
        Button(copy.lockButton) {
          withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) { gate.lock() }
        }
        .font(.sans(15, .semibold, .subheadline))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface2))
      }
    }
    .padding(16)
    .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
    .overlay {
      if let holdStart {
        GrownUpProgress(start: holdStart, gate: gate)
      }
    }
    .sensoryFeedback(.success, trigger: unlocked) { _, now in now }
    // Locked, the card is one element VoiceOver can land on and run the action from; unlocked,
    // its Lock button must stay reachable.
    .accessibilityElement(children: unlocked ? .contain : .combine)
    .accessibilityActions {
      if !unlocked {
        Button(copy.actionName) { confirming = true }
      }
    }
    .confirmationDialog(copy.confirmTitle, isPresented: $confirming, titleVisibility: .visible) {
      Button(copy.confirmButton) {
        withAnimation(grownUpAnimation(reduceMotion: reduceMotion)) { gate.unlock(at: Date()) }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(copy.confirmMessage)
    }
  }
}

/// A line along the card's bottom edge that fills as the hold nears its end. With Reduce Motion
/// it moves in steps rather than continuously.
private struct GrownUpProgress: View {
  let start: Date
  let gate: GrownUpGate
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: reduceMotion ? 0.5 : nil)) { context in
      let progress = gate.holdProgress(heldFor: context.date.timeIntervalSince(start))
      GeometryReader { geometry in
        VStack(spacing: 0) {
          Spacer(minLength: 0)
          HStack(spacing: 0) {
            Rectangle().fill(palette.firefly).frame(width: geometry.size.width * progress)
            Spacer(minLength: 0)
          }
          .frame(height: 4)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 24))
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

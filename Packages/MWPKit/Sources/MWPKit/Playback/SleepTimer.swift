import Foundation
import Observation

public enum SleepTimerMode: Sendable, Hashable {
  case off
  case endOfStory
  case minutes(Int)
  /// Stop when the Nth story of this run reaches its natural end. The story playing when the
  /// timer is set is story 1; see `SleepTimer.storiesStarted` for how the run is counted.
  case stories(Int)

  /// The minute values the timer offers.
  public static let minuteOptions = [15, 30, 45]
  /// The story counts `.stories(n)` accepts; anything else is rejected by `SleepTimer.set`.
  public static let storyRange = 1...9
  /// The story counts the UI offers (1 is "End of story").
  public static let storyChoices = Array(2...9)
}

/// Cancels one scheduled sleep-timer firing.
public struct SleepTimerCancellation {
  private let action: @MainActor () -> Void
  public init(_ action: @escaping @MainActor () -> Void) { self.action = action }
  @MainActor public func cancel() { action() }
}

/// Runs the timer's action later. Injected so tests don't sleep.
@MainActor public protocol SleepScheduling {
  func schedule(
    after seconds: TimeInterval, _ fire: @escaping @MainActor @Sendable () async -> Void
  )
    -> SleepTimerCancellation
}

/// Real scheduler backed by `Task.sleep`.
public struct TaskSleepScheduler: SleepScheduling {
  public init() {}

  public func schedule(
    after seconds: TimeInterval, _ fire: @escaping @MainActor @Sendable () async -> Void
  ) -> SleepTimerCancellation {
    let task = Task { @MainActor in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      await fire()
    }
    return SleepTimerCancellation { task.cancel() }
  }
}

/// Bedtime timer: `.minutes` fires through the scheduler; `.endOfStory` and `.stories` are read
/// by the engine when a story ends. Either way the timer turns itself off once it has acted.
///
/// `.stories(n)` counts the stories its run has started. The story playing when the timer is set
/// is number 1, whether it is paused or half way (resuming or choosing it again adds nothing).
/// Every later story that starts adds one: Next, the auto-advance, a story the listener picks.
/// Previous, to the same story or an earlier one, adds nothing, so going back never lengthens
/// the run. The engine stops the run when the story whose number has reached n plays to its
/// natural end.
@MainActor @Observable public final class SleepTimer {
  public private(set) var mode: SleepTimerMode = .off
  /// The number of the story a `.stories(n)` run is on: 0 until one has started, then 1 and up
  /// (it can pass n when Next is used in the last story). Always 0 in any other mode.
  public private(set) var storiesStarted = 0
  /// The story `storiesStarted` counts: starting it again adds nothing.
  @ObservationIgnored private var runStoryId: String?

  @ObservationIgnored private let scheduler: any SleepScheduling
  @ObservationIgnored private var pending: SleepTimerCancellation?
  /// Set by the engine: pause and flush.
  @ObservationIgnored var onFire: (@MainActor @Sendable () async -> Void)?
  /// Set by the engine: the mode changed (set, cleared or fired), for what a remote receiver
  /// was told to play after the current story.
  @ObservationIgnored var onChange: (@MainActor () -> Void)?

  public init(scheduler: any SleepScheduling = TaskSleepScheduler()) {
    self.scheduler = scheduler
  }

  /// Returns false (and changes nothing) for a minute value not in `minuteOptions` or a story
  /// count outside `storyRange`. Any accepted change starts a new run: the count goes back to 0.
  @discardableResult public func set(_ newMode: SleepTimerMode) -> Bool {
    if case .minutes(let m) = newMode, !SleepTimerMode.minuteOptions.contains(m) { return false }
    if case .stories(let n) = newMode, !SleepTimerMode.storyRange.contains(n) { return false }
    pending?.cancel()
    pending = nil
    mode = newMode
    storiesStarted = 0
    runStoryId = nil
    if case .minutes(let m) = newMode {
      pending = scheduler.schedule(after: TimeInterval(m * 60)) { [weak self] in
        await self?.fire()
      }
    }
    onChange?()
    return true
  }

  /// The number `storiesStarted` would have once `episodeId` starts, `steps` stories on from the
  /// one the run is on: 1 for a story that follows (Next, advance, a pick), 0 for Previous. The
  /// story the run is already on adds nothing, and the first story of a run is always number 1.
  func storyNumber(afterStarting episodeId: String, steps: Int = 1) -> Int {
    guard case .stories = mode else { return 0 }
    if storiesStarted == 0 { return 1 }
    return episodeId == runStoryId ? storiesStarted : storiesStarted + steps
  }

  /// `episodeId` started (or became the one the speaker is on): see `storyNumber`.
  func storyStarted(_ episodeId: String, steps: Int = 1) {
    guard case .stories = mode else { return }
    storiesStarted = storyNumber(afterStarting: episodeId, steps: steps)
    runStoryId = episodeId
  }

  /// The story the run is on has number n or more: it is the last of the run.
  var isOnLastStory: Bool {
    guard case .stories(let n) = mode else { return false }
    return storiesStarted >= n
  }

  private func fire() async {
    pending = nil
    mode = .off
    // Pause first: what a receiver is told to play afterwards is then loaded paused.
    await onFire?()
    onChange?()
  }
}

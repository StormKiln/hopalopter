import Foundation
import Observation

public enum SleepTimerMode: Sendable, Equatable {
  case off
  case endOfStory
  case minutes(Int)

  /// The minute values the timer offers.
  public static let minuteOptions = [15, 30, 45]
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

/// Bedtime timer: `.minutes` fires through the scheduler; `.endOfStory` is read by the
/// engine when a story ends. Either way the timer turns itself off once it has acted.
@MainActor @Observable public final class SleepTimer {
  public private(set) var mode: SleepTimerMode = .off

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

  /// Returns false (and changes nothing) for a minute value not in `minuteOptions`.
  @discardableResult public func set(_ newMode: SleepTimerMode) -> Bool {
    if case .minutes(let m) = newMode, !SleepTimerMode.minuteOptions.contains(m) { return false }
    pending?.cancel()
    pending = nil
    mode = newMode
    if case .minutes(let m) = newMode {
      pending = scheduler.schedule(after: TimeInterval(m * 60)) { [weak self] in
        await self?.fire()
      }
    }
    onChange?()
    return true
  }

  private func fire() async {
    pending = nil
    mode = .off
    // Pause first: what a receiver is told to play afterwards is then loaded paused.
    await onFire?()
    onChange?()
  }
}

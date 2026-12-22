import Foundation

public enum StartReason: Sendable {
  case sequentialAdvance
  case userSelected
  case startOver
}

public enum PlaybackRules {
  /// Seconds from the end within which an episode counts as finished.
  private static let finishedThreshold: Double = 5

  /// Whether a play-through that began at `startedAt` (`ProfileState.updatedAt`) was heard to the
  /// end. A finished story saves place 0:00 and records a listen, but so does a story heard
  /// before that was started again and stopped at its start: only a listen from this
  /// play-through tells them apart.
  public static func isFinished(position: Double, lastListen: Date?, startedAt: Date) -> Bool {
    position <= 0 && isCounted(lastListen: lastListen, startedAt: startedAt)
  }

  /// Whether the play-through that began at `startedAt` has its listen already.
  public static func isCounted(lastListen: Date?, startedAt: Date) -> Bool {
    guard let lastListen else { return false }
    return epochMillis(lastListen) >= epochMillis(startedAt)
  }

  /// Where playback should begin.
  /// - Parameters:
  ///   - savedPositions: saved positions for the current listeners (nil = none saved, counts as 0).
  ///   - duration: episode length in seconds; `<= 0` means unknown, which disables the near-end rule.
  public static func startPosition(
    reason: StartReason, savedPositions: [Double?], duration: Double
  ) -> Double {
    switch reason {
    case .sequentialAdvance, .startOver:
      return 0
    case .userSelected:
      let earliest = max(0, savedPositions.map { $0 ?? 0 }.min() ?? 0)
      if duration > 0, earliest >= duration - finishedThreshold { return 0 }
      return earliest
    }
  }
}

public enum StartReason: Sendable {
  case sequentialAdvance
  case userSelected
  case startOver
}

public enum PlaybackRules {
  /// Seconds from the end within which an episode counts as finished.
  private static let finishedThreshold: Double = 5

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

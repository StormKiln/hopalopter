import Foundation

/// The receiver's player state, as the Cast SDK reports it, without the SDK.
public enum ReceiverPlayerState: Sendable, Equatable {
  case unknown, idle, playing, paused, buffering, loading
}

/// Why an idle receiver went idle.
public enum ReceiverIdleReason: Sendable, Equatable {
  case none, finished, cancelled, interrupted, error
}

/// The receiver's states as `RemoteStatus`es (kept SDK-free so the rule is tested).
public enum RemoteStatusMapping {
  /// `.idle` maps only for FINISHED and ERROR; cancelled or interrupted means replaced or
  /// stopped elsewhere. FINISHED while the queue goes on (`queueContinues`: there is a next
  /// item, or one is being preloaded) is the receiver moving to the next item by itself, not an
  /// end: `.itemFinished`.
  public static func status(
    state: ReceiverPlayerState, idleReason: ReceiverIdleReason, position: Double,
    queueContinues: Bool
  ) -> RemoteStatus? {
    switch state {
    case .playing: return .playing(position)
    case .paused: return .paused(position)
    case .buffering, .loading: return .buffering
    case .idle:
      switch idleReason {
      case .finished: return queueContinues ? .itemFinished : .ended
      case .error: return .failed("The speaker stopped playing this story.")
      default: return nil
      }
    case .unknown: return nil
    }
  }
}

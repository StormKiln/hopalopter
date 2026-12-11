import Foundation

/// The receiver's player state, as the Cast SDK reports it, without the SDK.
public enum ReceiverPlayerState: Sendable, Equatable {
  case unknown, idle, playing, paused, buffering, loading
}

/// Why an idle receiver went idle.
public enum ReceiverIdleReason: Sendable, Equatable {
  case none, finished, cancelled, interrupted, error
}

/// Why a load request was no longer tracked (`GCKRequestAbortReason`), without the SDK.
public enum LoadAbortReason: Sendable, Equatable {
  /// A newer request of the same kind took over.
  case replaced
  /// The request was cancelled: never by the app, so by the SDK (e.g. the connection went).
  case cancelled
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

  /// What an aborted load of ours means: a replaced one, nothing (the newer load reports). A
  /// cancelled one is a failure only while the session is up; while it is suspended or ending
  /// (`sessionInterrupted`) the story isn't over: a resume adopts what the receiver has, or
  /// reloads, and an end brings the story back here. Reported as failed then, the story would
  /// end and the resume would find nothing loaded to put back on the speaker.
  public static func loadAborted(_ reason: LoadAbortReason, sessionInterrupted: Bool)
    -> RemoteStatus?
  {
    switch reason {
    case .replaced: return nil
    case .cancelled:
      return sessionInterrupted ? nil : .failed("The speaker couldn't play this story.")
    }
  }
}

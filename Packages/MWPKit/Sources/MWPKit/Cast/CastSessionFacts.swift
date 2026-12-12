import Foundation

/// Why the SDK suspended the Cast session, as far as the model cares (the SDK adapter maps its
/// `GCKConnectionSuspendReason`).
public enum CastSuspendReason: Sendable, Equatable {
  case appBackgrounded
  case networkError
  case networkNotReachable
  case appTerminated
  case other

  /// The connection to the speaker is gone (as opposed to the app, or the SDK, going away).
  var isNetwork: Bool {
    switch self {
    case .appBackgrounded, .networkError, .networkNotReachable: true
    case .appTerminated, .other: false
    }
  }
}

/// The error the SDK ended a session with (`didEndCastSession:withError:`), for deciding whether
/// the speaker was lost or let go. Plain values: no messages, no URLs.
public struct CastSessionEndError: Sendable, Equatable {
  /// `GCKErrorCode` when `isCastError`.
  public var code: Int
  /// The error is in the SDK's own domain (`kGCKErrorDomain`), so `code` is a `GCKErrorCode`.
  public var isCastError: Bool

  public init(code: Int, isCastError: Bool) {
    self.code = code
    self.isCastError = isCastError
  }

  /// The receiver application is no longer there (not found, not running, or stopped when
  /// resumed or joined: someone else cast, or the speaker was told to stop): the speaker is not
  /// playing our queue any more.
  var receiverIsGone: Bool {
    isCastError && [20, 21, 104, 105, 106, 107, 108].contains(code)
  }

  /// The connection broke: network error (1), timeout (2), app went to the background (91), the
  /// connection was closed (92).
  var isNetwork: Bool {
    isCastError && [1, 2, 91, 92].contains(code)
  }
}

/// Where the last moment a Cast session may still be resumed is kept across launches (a time,
/// nothing else: no speaker name, no id).
@MainActor public protocol CastResumeMarking {
  func load() -> Date?
  /// nil forgets it.
  func save(_ date: Date?)
}

/// `CastResumeMarking` in UserDefaults (device-local: never synced).
@MainActor public struct UserDefaultsCastResumeMarker: CastResumeMarking {
  public static let defaultsKey = "mwp.castResumable"
  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  public func load() -> Date? { defaults.object(forKey: Self.defaultsKey) as? Date }

  public func save(_ date: Date?) {
    if let date {
      defaults.set(date, forKey: Self.defaultsKey)
    } else {
      defaults.removeObject(forKey: Self.defaultsKey)
    }
  }
}

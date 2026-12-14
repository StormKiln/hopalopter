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

/// What discovery last saw of a speaker (the SDK adapter fills it from `GCKDevice`): used to decide
/// whether a speaker the SDK gave up on may be joined again without the user asking. Plain
/// values, no names.
public struct SpeakerSighting: Sendable, Equatable {
  /// When discovery saw it (a fresh scan or an update).
  public var at: Date
  /// No application runs on it.
  public var isIdle: Bool
  /// An application runs on it (some sender's).
  public var isBusy: Bool
  /// What the speaker says it is doing (`GCKDevice.statusText`), when it says.
  public var statusText: String?

  public init(at: Date, isIdle: Bool, isBusy: Bool, statusText: String?) {
    self.at = at
    self.isIdle = isIdle
    self.isBusy = isBusy
    self.statusText = statusText
  }
}

/// Where the last moment a Cast session may still be resumed is kept across launches (a time,
/// nothing else: no speaker name, no id).
@MainActor public protocol CastResumeMarking {
  func load() -> Date?
  /// nil forgets it (and the queue's tag with it).
  func save(_ date: Date?)
  /// The tag of the queue this app last sent to the speaker: the only media a relaunched
  /// session adopts (another sender's stories of the same catalog are not ours to load over).
  func loadQueueNonce() -> String?
  func saveQueueNonce(_ nonce: String?)
}

extension CastResumeMarking {
  public func loadQueueNonce() -> String? { nil }
  public func saveQueueNonce(_ nonce: String?) {}
}

/// `CastResumeMarking` in UserDefaults (device-local: never synced).
@MainActor public struct UserDefaultsCastResumeMarker: CastResumeMarking {
  public static let defaultsKey = "mwp.castResumable"
  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  public static let nonceKey = "mwp.castQueueNonce"

  public func load() -> Date? { defaults.object(forKey: Self.defaultsKey) as? Date }

  public func save(_ date: Date?) {
    if let date {
      defaults.set(date, forKey: Self.defaultsKey)
    } else {
      defaults.removeObject(forKey: Self.defaultsKey)
      defaults.removeObject(forKey: Self.nonceKey)
    }
  }

  public func loadQueueNonce() -> String? { defaults.string(forKey: Self.nonceKey) }

  public func saveQueueNonce(_ nonce: String?) {
    if let nonce {
      defaults.set(nonce, forKey: Self.nonceKey)
    } else {
      defaults.removeObject(forKey: Self.nonceKey)
    }
  }
}

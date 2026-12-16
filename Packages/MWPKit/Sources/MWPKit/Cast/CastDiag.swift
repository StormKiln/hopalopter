import CryptoKit
import Foundation
import os

/// Cast diagnostics (#149, `docs/design/cast-background.md`, Phase 0b): one-line `notice` records
/// in `MagicWoods` / `cast-diag` that `idevicesyslog` relays, and the helpers behind them.
///
/// Every line starts with `cast-diag`, so `idevicesyslog -m cast-diag` keeps exactly these (the
/// syslog relay prints neither subsystem nor category). A line holds booleans, enums, counts,
/// durations and a speaker's short hash: never a URL (it carries the audio key), a host, a
/// speaker's name, or a family's or listener's name.
public enum CastDiag {
  /// The first word of every line.
  public static let tag = "cast-diag"

  private static let log = Logger(subsystem: "MagicWoods", category: "cast-diag")
  private static let sdkLog = Logger(subsystem: "MagicWoods", category: "gck")

  /// Writes one `cast-diag <event> k=v ...` line at `notice`.
  public static func note(_ event: String, _ fields: [(String, String)] = []) {
    let text = line(event, fields)
    log.notice("\(text, privacy: .public)")
  }

  /// Writes one allowlisted SDK log line (category `gck`) at `notice`.
  public static func noteSDK(_ allowlisted: String) {
    let text = "\(tag) gck \(allowlisted)"
    sdkLog.notice("\(text, privacy: .public)")
  }

  // MARK: Formatting

  /// `cast-diag <event> k=v k=v`: values carry no whitespace, so a line splits on spaces.
  public static func line(_ event: String, _ fields: [(String, String)] = []) -> String {
    var parts = [tag, event]
    for (key, value) in fields { parts.append("\(key)=\(token(value))") }
    return parts.joined(separator: " ")
  }

  /// `yes` / `no`, the form every flag takes in a line.
  public static func flag(_ value: Bool) -> String { value ? "yes" : "no" }

  /// Whole seconds from `since` to `now`, never negative; `none` when there is no `since`.
  public static func seconds(since: Date?, now: Date) -> String {
    guard let since else { return "none" }
    return String(max(0, Int(now.timeIntervalSince(since).rounded())))
  }

  /// Whole seconds, or `none` for nil, a negative value or one the system gives for "unlimited"
  /// (`UIApplication.backgroundTimeRemaining` is `.greatestFiniteMagnitude` in the foreground).
  public static func seconds(_ value: Double?) -> String {
    guard let value, value >= 0, value < 1_000_000 else { return "none" }
    return String(Int(value.rounded()))
  }

  private static func token(_ value: String) -> String {
    let flattened = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: "_")
    return flattened.isEmpty ? "none" : flattened
  }

  /// Whole milliseconds of `duration`, for a delay in a line.
  public static func milliseconds(_ duration: Duration) -> String {
    let parts = duration.components
    return String(
      max(0, Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)))
  }

  // MARK: The last lock-screen or CarPlay command

  private static let lastRemoteCommand = OSAllocatedUnfairLock<ContinuousClock.Instant?>(
    initialState: nil)

  /// How long a remote command is the "cause" of what follows in the Cast path.
  static let remoteCommandWindow: Duration = .seconds(30)

  /// A lock-screen, Control Center, headphone or CarPlay command arrived just now.
  public static func noteRemoteCommandReceived() {
    lastRemoteCommand.withLock { $0 = ContinuousClock.now }
  }

  /// Milliseconds since the last remote command, when it was within 30 s (the Cast path's lines
  /// carry it, so a command's delay can be read across them); `none` otherwise.
  public static func sinceRemoteCommand(now: ContinuousClock.Instant = .now) -> String {
    guard let at = lastRemoteCommand.withLock({ $0 }), now - at < remoteCommandWindow else {
      return "none"
    }
    return milliseconds(now - at)
  }

  // MARK: Speaker identity

  /// A short, stable stand-in for a speaker's id (the first four bytes of its SHA-256, in hex):
  /// the same speaker has the same hash in every run, and the id and name cannot be read from it.
  public static func speakerHash(_ id: String?) -> String {
    guard let id, !id.isEmpty else { return "none" }
    let digest = SHA256.hash(data: Data(id.utf8))
    return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: SDK log allowlist

  /// The messages of the Cast SDK's own logger worth relaying: sessions, connections and
  /// devices (the rest is noise).
  public static func isRelayable(_ message: String) -> Bool {
    message.range(
      of: "session|socket|heartbeat|resum|suspend|reconnect|disconnect|device",
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  /// The longest SDK message relayed, in characters.
  static let maxSDKMessageLength = 400

  /// A Cast SDK message reduced to what can be shown: an allowlist, not a blacklist. The message
  /// is cut into words and punctuation, and only these survive; every other word becomes `…`
  /// (consecutive ones collapse into one):
  /// - a word of the SDK's own vocabulary (`vocabulary`: session, socket, heartbeat, ...), alone
  ///   or as the parts of a camelCase or snake_case identifier (`heartbeatChannelDidTimeout`);
  /// - an integer of at most six digits (`57`, `-5`);
  /// - an error domain constant (`errorDomains`);
  /// - the punctuation `= , ; ( ) [ ] < >`, and `:` after a word or inside a selector.
  ///
  /// So a quote, a brace, a slash, a percent sign, a URL, a host, an address, an id, a key, a
  /// name, a title or a status text can never be emitted, whatever shape it comes in, because
  /// nothing but a vocabulary word can pass. A speaker whose name is itself a vocabulary word
  /// ("Session") shows as that word.
  public static func allowlisted(_ message: String) -> String {
    var pieces: [String] = []
    var chunk = ""
    func flush() {
      guard !chunk.isEmpty else { return }
      pieces.append(classified(chunk))
      chunk = ""
    }
    let characters = Array(message)
    for (index, character) in characters.enumerated() {
      let next = index + 1 < characters.count ? characters[index + 1] : nil
      if character.isWhitespace {
        flush()
        pieces.append(" ")
      } else if "=,;()[]<>".contains(character) {
        flush()
        pieces.append(String(character))
      } else if character == ":" && (next == nil || next!.isWhitespace) {
        flush()
        pieces.append(":")
      } else if character == "-" && next == "[" {
        flush()  // `-[Class method]`: the method prefix
      } else {
        chunk.append(character)
      }
    }
    flush()
    // One `…` for a run of them, one space for a run of spaces.
    var out: [String] = []
    for piece in pieces {
      if piece == " ", out.last == " " || out.isEmpty { continue }
      if piece == "…" {
        if out.last == "…" { continue }
        if out.count >= 2, out.last == " ", out[out.count - 2] == "…" {
          out.removeLast()
          continue
        }
      }
      out.append(piece)
    }
    var text = out.joined().trimmingCharacters(in: .whitespaces)
    if text.count > maxSDKMessageLength { text = String(text.prefix(maxSDKMessageLength)) + "…" }
    return text
  }

  /// What a run of non-space, non-punctuation characters becomes: itself or `…`.
  private static func classified(_ chunk: String) -> String {
    // A sentence's own full stop, exclamation or question mark is not part of the word.
    var core = Substring(chunk)
    while core.count > 1, let last = core.last, ".!?".contains(last) { core = core.dropLast() }
    let word = String(core)
    if isSmallInteger(word) || errorDomains.contains(word) { return word }
    // `didDisconnectWithError:` inside a selector: each part between colons on its own, and at
    // least one of them a word (a clock time or an IPv6 address is only numbers).
    let segments = word.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard !segments.isEmpty else { return "…" }
    var sawWord = false
    for segment in segments where !segment.isEmpty {
      if isSmallInteger(segment) { continue }
      guard isIdentifierOfVocabulary(segment) else { return "…" }
      sawWord = true
    }
    return sawWord ? word : "…"
  }

  /// A word the output may hold, as `allowlisted` produced it: `…`-free, made of vocabulary,
  /// small integers and colons only.
  static func isVocabulary(_ word: String) -> Bool {
    if isSmallInteger(word) || errorDomains.contains(word) { return true }
    let segments = word.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
    guard !segments.isEmpty else { return false }
    return segments.allSatisfy { isSmallInteger($0) || isIdentifierOfVocabulary($0) }
  }

  /// An integer of at most six digits, with an optional minus sign.
  static func isSmallInteger(_ word: String) -> Bool {
    let digits = word.hasPrefix("-") ? word.dropFirst() : Substring(word)
    return (1...6).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
  }

  /// Letters, digits and `_` only, and every part (camelCase, acronym, snake_case, digits run) a
  /// vocabulary word or a small integer.
  private static func isIdentifierOfVocabulary(_ word: String) -> Bool {
    guard !word.isEmpty,
      word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
    else { return false }
    let whole = NSRange(word.startIndex..., in: word)
    var parts: [String] = []
    for match in identifierParts.matches(in: word, range: whole) {
      guard let range = Range(match.range, in: word) else { return false }
      parts.append(String(word[range]))
    }
    // The parts and the underscores must be the whole word.
    guard parts.joined().count + word.filter({ $0 == "_" }).count == word.count else {
      return false
    }
    return parts.allSatisfy { part in
      if part.first?.isNumber == true { return isSmallInteger(part) }
      return vocabulary.contains(part.lowercased())
    }
  }

  private static let identifierParts = try! NSRegularExpression(
    pattern: "[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")

  /// Error domain constants, kept whole (`Domain=com.google.cast.GCKError`).
  static let errorDomains: Set<String> = [
    "kGCKErrorDomain", "GCKErrorDomain", "com.google.cast.GCKError", "com.google.GCKError",
    "com.google.GCKMDNSError", "com.google.GCKNError", "GCKPBErrorDomain", "NSURLErrorDomain",
    "NSPOSIXErrorDomain", "NSCocoaErrorDomain", "NSOSStatusErrorDomain", "kCFErrorDomainCFNetwork",
  ]

  /// The SDK's vocabulary, lowercase: the words of the messages the relay exists for (sessions,
  /// sockets, heartbeats, resuming, suspending, devices), taken from the format strings in the
  /// framework (`strings GoogleCast`), plus the small words that join them. Nothing here can
  /// name a person, a place, a story or a speaker. Keep it small and reviewed.
  static let vocabulary: Set<String> = [
    // The subjects.
    "session", "sessions", "socket", "sockets", "heartbeat", "device", "devices", "channel",
    "channels", "transport", "media", "receiver", "sender", "application", "app", "network",
    "reachability", "connection", "connector", "controller", "manager", "discovery", "request",
    "response", "message", "messages", "text", "binary", "namespace", "namespaces", "queue",
    "gck", "cast", "context", "client", "server", "lan", "wake", "auth", "tcp", "mdns",
    // The verbs and their forms.
    "start", "starts", "started", "starting", "stop", "stops", "stopped", "stopping", "end",
    "ends", "ended", "ending", "resume", "resumes", "resumed", "resuming", "suspend", "suspends",
    "suspended", "suspending", "connect", "connects", "connected", "connecting", "disconnect",
    "disconnects", "disconnected", "disconnecting", "reconnect", "reconnects", "reconnected",
    "reconnecting", "join", "joins", "joined", "joining", "launch", "launched", "launching",
    "open", "opened", "opening", "close", "closed", "closing", "fail", "fails", "failed",
    "failure", "cancel", "cancelled", "canceled", "retry", "retries", "schedule", "scheduled",
    "update", "updates", "updated", "probe", "prober", "check", "checked", "send", "sent",
    "receive", "received", "add", "added", "remove", "removed", "register", "registered",
    "authenticate", "authenticated", "accept", "accepted", "attach", "attached", "detach",
    "detached", "handle", "handled", "load", "loaded", "loading", "pause", "paused", "play",
    "playing", "ping", "pong", "timeout", "timed",
    // The nouns of a state.
    "error", "errors", "code", "domain", "reason", "state", "status", "id", "background",
    "foreground", "active", "inactive", "idle", "busy", "ready", "connectivity", "reachable",
    "unreachable", "available", "unavailable", "internal", "user", "initiated", "automatic",
    // Joining words.
    "did", "will", "should", "can", "could", "is", "are", "was", "were", "has", "have", "had",
    "with", "without", "to", "from", "for", "on", "in", "of", "and", "or", "not", "no", "yes",
    "the", "this", "that", "by", "at", "as", "it", "its", "be", "been", "ok", "true", "false",
    "null", "nil", "none", "unknown", "self", "set", "get", "new", "old", "last", "next", "when",
    "while", "if", "then", "after", "before", "again", "now", "up", "down", "out", "all", "any",
  ]
}

/// The two hidden switches (`CastDiagSwitches.sdkLogsKey`, `.suspendInBackgroundKey`), read once
/// at launch. They are ordinary `UserDefaults` booleans, so the same key is set by the Settings
/// app (the app's page, `Settings.bundle`: the owner on a TestFlight build) or by a launch argument
/// (`-CastDiagSdkLogs YES`: Xcode, `simctl launch`). Both default to off, which is the app's
/// behaviour without diagnostics.
public struct CastDiagSwitches: Sendable, Equatable {
  /// Route the Cast SDK's own log into `MagicWoods` / `gck`, through an allowlist.
  public var sdkLogs: Bool
  /// `GCKCastOptions.suspendSessionsWhenBackgrounded` YES (the SDK is told the app went to the
  /// background and resumes the session on return); off is NO, as the app has always set it.
  public var suspendInBackground: Bool

  public static let sdkLogsKey = "CastDiagSdkLogs"
  public static let suspendInBackgroundKey = "CastDiagSuspendInBackground"

  public init(sdkLogs: Bool = false, suspendInBackground: Bool = false) {
    self.sdkLogs = sdkLogs
    self.suspendInBackground = suspendInBackground
  }

  public init(defaults: UserDefaults) {
    self.init(
      sdkLogs: defaults.bool(forKey: Self.sdkLogsKey),
      suspendInBackground: defaults.bool(forKey: Self.suspendInBackgroundKey))
  }

  /// The two switches as the `launch` line shows them.
  public var fields: [(String, String)] {
    [
      ("sdkLogs", CastDiag.flag(sdkLogs)),
      ("suspendInBackground", CastDiag.flag(suspendInBackground)),
    ]
  }
}

extension CastSessionModel.State {
  /// The state without the speaker's name, for a log line.
  public var diagName: String {
    switch self {
    case .idle: "idle"
    case .connecting: "connecting"
    case .connected: "connected"
    case .suspended: "suspended"
    case .ending: "ending"
    }
  }
}

extension NSError {
  /// Domain, code and the underlying error's domain and code, for a diagnostics line. Never the
  /// description or user info (they can name a speaker or a URL).
  public var castDiagFields: [(String, String)] {
    var fields = [("errDomain", domain), ("errCode", String(code))]
    if let under = userInfo[NSUnderlyingErrorKey] as? NSError {
      fields += [("underDomain", under.domain), ("underCode", String(under.code))]
    }
    return fields
  }
}

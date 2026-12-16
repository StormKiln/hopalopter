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

  /// Writes one redacted SDK log line (category `gck`) at `notice`.
  public static func noteSDK(_ redacted: String) {
    let text = "\(tag) gck \(redacted)"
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

  // MARK: SDK log redaction

  /// The messages of the Cast SDK's own logger worth relaying: sessions, connections and
  /// devices (the rest is noise).
  public static func isRelayable(_ message: String) -> Bool {
    message.range(
      of: "session|socket|heartbeat|resum|suspend|reconnect|disconnect|device",
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  /// The longest SDK message relayed, in characters.
  static let maxSDKMessageLength = 400

  /// `message` with everything that could identify a story, a family or a speaker removed. This
  /// is default-deny: besides the speaker names the app has seen (`knownNames`, matched on word
  /// boundaries), it removes every quoted string, every JSON object and list, every
  /// `key = value` for the keys that carry names, titles, status text, places and ids, every
  /// URL (percent-decoded first), query string, path, host (any top-level domain) and address,
  /// and long tokens. Whitespace is collapsed and the length capped.
  ///
  /// What it cannot know is a name written bare in prose that the app has not learned; the
  /// switch that relays the SDK's log stays off by default for that reason.
  public static func redact(_ message: String, knownNames: [String] = []) -> String {
    // One apostrophe, so `Emma’s` and `Emma's` are the same name.
    var text = message.replacingOccurrences(of: "\u{2019}", with: "'")
    for name in knownNames.sorted(by: { $0.count > $1.count }) {
      let name = name.replacingOccurrences(of: "\u{2019}", with: "'")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard name.count >= 2 else { continue }
      let pattern =
        "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: name)
        + "(?![\\p{L}\\p{N}])"
      text = Rule(pattern, "<speaker>", options: [.caseInsensitive]).apply(to: text)
    }
    // URLs, hosts and queries first, while any `%20`, `%22`, `%27`, `%29` in them still keeps
    // them in one piece; then the decoded text goes through every rule again.
    for rule in urlRules { text = rule.apply(to: text) }
    text = percentDecoded(text)
    text = withoutStructures(text)
    for rule in urlRules + rules {
      text = rule.apply(to: text)
    }
    text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    if text.count > maxSDKMessageLength { text = String(text.prefix(maxSDKMessageLength)) + "…" }
    return text
  }

  /// `%3Fk%3D…` read as `?k=…`, twice over (a URL encoded inside a URL), so the URL and query
  /// rules see it. A run that decodes to whitespace, a quote or a bracket would end such a match
  /// early, so the whole word it is in (up to whitespace) becomes `<url>` instead.
  private static func percentDecoded(_ text: String) -> String {
    let encoded = Rule(#"(?:%[0-9A-Fa-f]{2})+"#, "")
    let breaking = CharacterSet.whitespacesAndNewlines.union(
      CharacterSet(charactersIn: "\"'`“”‘’()[]{}<>"))
    var result = text
    for _ in 0..<2 {
      let whole = NSRange(result.startIndex..., in: result)
      let matches = encoded.regex.matches(in: result, range: whole).reversed()
      guard !matches.isEmpty else { break }
      // Matches are taken last first, so an index before `swallowedFrom` is still good; one at
      // or after it was inside a word already replaced.
      var swallowedFrom: String.Index?
      for match in matches {
        guard let range = Range(match.range, in: result) else { continue }
        if let swallowedFrom, range.upperBound > swallowedFrom { continue }
        guard let decoded = String(result[range]).removingPercentEncoding else { continue }
        guard decoded.unicodeScalars.contains(where: { breaking.contains($0) }) else {
          result.replaceSubrange(range, with: decoded)
          continue
        }
        var lower = range.lowerBound
        while lower > result.startIndex, !result[result.index(before: lower)].isWhitespace {
          lower = result.index(before: lower)
        }
        var upper = range.upperBound
        while upper < result.endIndex, !result[upper].isWhitespace {
          upper = result.index(after: upper)
        }
        result.replaceSubrange(lower..<upper, with: "<url>")
        swallowedFrom = lower
      }
    }
    return result
  }

  /// JSON objects and the lists that hold keys or strings, innermost first, whole.
  private static func withoutStructures(_ text: String) -> String {
    let object = Rule(#"\{[^{}]*\}"#, "<json>")
    let list = Rule(#"\[[^\[\]]*[:="'][^\[\]]*\]"#, "<list>")
    var result = text
    for _ in 0..<12 {
      let next = list.apply(to: object.apply(to: result))
      if next == result { break }
      result = next
    }
    return result
  }

  private struct Rule {
    let regex: NSRegularExpression
    let template: String
    let accepts: (@Sendable (String) -> Bool)?

    init(
      _ pattern: String, _ template: String, options: NSRegularExpression.Options = [],
      accepts: (@Sendable (String) -> Bool)? = nil
    ) {
      // A malformed pattern is a programming error, caught by the tests at once.
      self.regex = try! NSRegularExpression(pattern: pattern, options: options)
      self.template = template
      self.accepts = accepts
    }

    func apply(to text: String) -> String {
      let whole = NSRange(text.startIndex..., in: text)
      guard let accepts else {
        return regex.stringByReplacingMatches(in: text, range: whole, withTemplate: template)
      }
      // Only the matches `accepts` agrees with are replaced (last first, so ranges stay valid).
      var result = text
      for match in regex.matches(in: text, range: whole).reversed() {
        guard let range = Range(match.range, in: result), accepts(String(result[range])) else {
          continue
        }
        result.replaceSubrange(range, with: template)
      }
      return result
    }
  }

  /// A value after `key =` or `key:`: a quoted string (it may hold an apostrophe), or what runs
  /// to the next delimiter.
  /// An id's value: a whole quoted string (it may hold spaces), or a run up to a delimiter.
  private static let idValue = #"("[^"\n]*"|'[^'\n]*'|[^\s;,>)\]}"']+)"#

  private static let keyValue = #"("[^"\n]*"|'.*?'(?=\s*(?:[,;>)\]}]|$))|[^,;>}\n]*)"#

  /// URLs, hosts with their paths, and loose query strings.
  private static let urlRules: [Rule] = [
    // Any URL, whatever the scheme (https, wss, cast): the audio key rides in its query.
    Rule(#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>)\]]*"#, "<url>"),
    // A host (any top-level domain) with its port and the path after it.
    Rule(
      #"(?<![A-Za-z0-9.\-])(?:[A-Za-z0-9\-]+\.)+[A-Za-z]{2,}(?::\d{1,5})?(?:/[^\s"'<>)\]]*)?(?![A-Za-z0-9\-])"#,
      "<host>"),
    // A query string or parameter left on its own (`?k=...`, `&token=...`).
    Rule(#"[?&][A-Za-z0-9_.\-]+=[^\s"'&]*"#, "<query>"),
  ]

  private static let rules: [Rule] = [
    // Fields that carry names, titles, status text, places: as `key = value`, `key: value` or
    // `"key": value`, whatever follows.
    Rule(
      #"(?<![\p{L}\p{N}_])("?(?:status(?:[ _]?text)?|title|subtitle|artist|album(?:[ _]?(?:name|title))?|display[ _]?name|friendly[ _]?name|device[ _]?name|model[ _]?name|name|fn|ssid|latitude|longitude|time[ _]?zone|location|ns[ _]?localized[ _]?description|localized[ _]?description|device)"?)(\s*[=:]\s*)"#
        + keyValue, "$1$2<redacted>",
      options: [.caseInsensitive]),
    // Ids, as `session ID = ...`, `deviceId: ...`.
    Rule(
      #"(?<![\p{L}\p{N}_])("?[A-Za-z]*[ _]?[A-Za-z]*id"?)(\s*[=:]\s*)"# + idValue,
      "$1$2<redacted>", options: [.caseInsensitive]),
    // Keys, tokens and the like, as `name=value` or `name: value`.
    Rule(
      #"\b(k|key|token|secret|auth|authorization|sig|signature|password|pwd|credential)s?\b(\s*[=:]\s*)("[^"]*"|'[^']*'|[^\s,;&"']+)"#,
      "$1$2<redacted>", options: [.caseInsensitive]),
    // Every quoted string, whatever it holds (a name in quotes, a title, an error's text).
    Rule(#""[^"\n]*""#, #""<str>""#),
    Rule("\u{201C}[^\u{201D}\n]*\u{201D}", "<str>"),
    Rule(#"(?<![\p{L}\p{N}])'[^'\n]*'(?![\p{L}\p{N}])"#, "'<str>'"),
    Rule(#"(?<![\p{L}\p{N}])'.*?'(?=\s*[,;>)\]}]|\s*$)"#, "'<str>'"),
    // A parenthesised name, as the SDK prints a device: `(Emma's Room)`.
    Rule(#"\((?=[^()]*['"])[^()]*\)"#, "(<str>)"),
    // File paths (the home folder's user name, container ids).
    Rule(#"(?<![\w<>])/(?:[^\s/"']+/)+[^\s"']*"#, "<path>"),
    Rule(#"\b(?:[0-9A-Fa-f]{2}[:\-]){5}[0-9A-Fa-f]{2}\b"#, "<mac>"),
    Rule(
      #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#, "<id>"),
    Rule(#"\b[0-9A-Fa-f]{32}\b"#, "<id>"),
    // IPv4, with an optional port.
    Rule(#"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d{1,5})?\b"#, "<ip>"),
    // IPv6: only what is plainly an address (`::`, or a letter, or eight groups), not a clock time.
    Rule(
      #"(?<![0-9A-Za-z:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Za-z:])"#, "<ip>",
      accepts: { match in
        match.contains("::") || match.filter({ $0 == ":" }).count >= 7
          || match.contains(where: { "abcdefABCDEF".contains($0) })
      }),
    // A long run of letters and digits with at least one digit: a key, a token, an id.
    Rule(#"\b(?=[A-Za-z0-9_\-+/=]*\d)[A-Za-z0-9_\-+/=]{24,}"#, "<token>"),
  ]
}

/// The two hidden switches (`CastDiagSwitches.sdkLogsKey`, `.suspendInBackgroundKey`), read once
/// at launch. They are ordinary `UserDefaults` booleans, so the same key is set by the Settings
/// app (the app's page, `Settings.bundle`: the owner on a TestFlight build) or by a launch argument
/// (`-CastDiagSdkLogs YES`: Xcode, `simctl launch`). Both default to off, which is the app's
/// behaviour without diagnostics.
public struct CastDiagSwitches: Sendable, Equatable {
  /// Route the Cast SDK's own log into `MagicWoods` / `gck`, redacted.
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

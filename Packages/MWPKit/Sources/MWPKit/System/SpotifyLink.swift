import Foundation

/// The Spotify album or playlist a grown-up saved for "After bedtime". It is only ever opened for
/// them to press play: Magic Woods never talks to Spotify. Not secret, but never logged.
///
/// Accepted: `https://open.spotify.com/album/<id>`, `https://open.spotify.com/playlist/<id>`
/// (optionally behind a locale segment such as `intl-de` or `intl-pt-BR`, which Spotify's web
/// links carry), `spotify:album:<id>` and `spotify:playlist:<id>`, where `<id>` is 22 letters and
/// digits (as Spotify's are). Anything else is refused: another host or scheme (a look-alike such as
/// `open.spotify.com.example`), a track or artist, a port or user in the address, extra path, or
/// text around the link. Query items (`si`, `utm_*`) and the fragment are dropped: `stored` keeps
/// only the canonical web link.
public struct SpotifyLink: Equatable, Sendable {
  public enum Kind: String, Sendable { case album, playlist }

  public let kind: Kind
  public let id: String

  static let host = "open.spotify.com"
  static let idLength = 22

  /// The link in the one form kept on the device.
  public var stored: String { "https://\(Self.host)/\(kind.rawValue)/\(id)" }

  /// What to open. The web link on purpose: iOS hands an `open.spotify.com` link to the Spotify
  /// app when it is installed (a universal link) and shows it in Safari otherwise, so the app
  /// never has to ask whether Spotify is installed.
  public var webURL: URL { URL(string: stored)! }

  /// The link in `text` (a pasted web link or a `spotify:` URI), or nil when it is not exactly one.
  public static func parse(_ text: String) -> SpotifyLink? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
      return nil
    }
    if text.lowercased().hasPrefix("spotify:") { return parseURI(text) }
    return parseWeb(text)
  }

  private static func parseURI(_ text: String) -> SpotifyLink? {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3, parts[0].lowercased() == "spotify" else { return nil }
    return make(kind: parts[1], id: parts[2])
  }

  private static func parseWeb(_ text: String) -> SpotifyLink? {
    guard let url = URLComponents(string: text), url.scheme?.lowercased() == "https",
      url.host?.lowercased() == host, url.port == nil, url.user == nil, url.password == nil
    else { return nil }
    var segments = url.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard segments.first == "" else { return nil }
    segments.removeFirst()
    if segments.last == "" { segments.removeLast() }  // one trailing slash
    if segments.count == 3, isLocale(segments[0]) { segments.removeFirst() }
    guard segments.count == 2 else { return nil }
    return make(kind: segments[0], id: segments[1])
  }

  /// `intl-de`, `intl-pt-BR`, `intl-es-419`: "intl-", two letters, and optionally "-" and a
  /// region of two or three letters or digits.
  private static func isLocale(_ segment: String) -> Bool {
    segment.range(
      of: "^intl-[a-z]{2}(-[a-z0-9]{2,3})?$", options: [.regularExpression, .caseInsensitive])
      != nil
  }

  private static func make(kind: String, id: String) -> SpotifyLink? {
    guard let kind = Kind(rawValue: kind.lowercased()), id.count == idLength,
      id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
    else { return nil }
    return SpotifyLink(kind: kind, id: id)
  }
}

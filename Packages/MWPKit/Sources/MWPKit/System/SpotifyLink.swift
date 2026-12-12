import Foundation

/// The Spotify album or playlist a grown-up saved for "After bedtime". It is only ever opened for
/// them to press play: Magic Woods never talks to Spotify. Not secret, but never logged.
///
/// Accepted: `https://open.spotify.com/album/<id>`, `https://open.spotify.com/playlist/<id>`,
/// `spotify:album:<id>` and `spotify:playlist:<id>`, where `<id>` is 22 letters and digits (as
/// Spotify's are). Anything else is refused: another host or scheme (a look-alike such as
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

  /// Spotify's own app link: opens the app directly when it is installed.
  var appURI: URL { URL(string: "spotify:\(kind.rawValue):\(id)")! }

  /// What to open: the `spotify:` URI when Spotify is installed, else the web link (which iOS may
  /// hand to Spotify, or show in Safari).
  public func openURL(spotifyInstalled: Bool) -> URL {
    spotifyInstalled ? appURI : URL(string: stored)!
  }

  /// The URL the installed-check asks about (needs `LSApplicationQueriesSchemes` `spotify`).
  public static let installCheckURL = URL(string: "spotify:")!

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
    guard segments.count == 2 else { return nil }
    return make(kind: segments[0], id: segments[1])
  }

  private static func make(kind: String, id: String) -> SpotifyLink? {
    guard let kind = Kind(rawValue: kind.lowercased()), id.count == idLength,
      id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
    else { return nil }
    return SpotifyLink(kind: kind, id: id)
  }
}

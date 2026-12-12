import Foundation
import Testing

@testable import MWPKit

/// The "After bedtime" link: strict validation, canonical storage, and what is opened. The id is
/// made up (22 letters and digits, as Spotify's are).
@Suite struct SpotifyLinkTests {
  static let id = "AbCdEf0123456789xyzXYZ"

  @Test func acceptsAlbumAndPlaylistWebLinks() throws {
    let album = try #require(SpotifyLink.parse("https://open.spotify.com/album/\(Self.id)"))
    #expect(album.kind == .album && album.id == Self.id)
    let playlist = try #require(SpotifyLink.parse("https://open.spotify.com/playlist/\(Self.id)"))
    #expect(playlist.kind == .playlist && playlist.id == Self.id)
  }

  @Test func acceptsSpotifyURIs() throws {
    let album = try #require(SpotifyLink.parse("spotify:album:\(Self.id)"))
    #expect(album.kind == .album && album.id == Self.id)
    let playlist = try #require(SpotifyLink.parse("spotify:playlist:\(Self.id)"))
    #expect(playlist.kind == .playlist && playlist.id == Self.id)
  }

  @Test func trimsSurroundingWhitespaceAndAcceptsATrailingSlash() throws {
    #expect(SpotifyLink.parse("  https://open.spotify.com/album/\(Self.id)/\n") != nil)
  }

  @Test func stripsTrackingQueryItemsWhenSaving() throws {
    let link = try #require(
      SpotifyLink.parse(
        "https://open.spotify.com/playlist/\(Self.id)?si=abc123&utm_source=copy-link&utm_medium=share#frag"
      ))
    #expect(link.stored == "https://open.spotify.com/playlist/\(Self.id)")
    for fragment in ["?", "si=", "utm_", "#"] { #expect(!link.stored.contains(fragment)) }
  }

  @Test func storedFormParsesBackToTheSameLink() throws {
    for text in ["spotify:album:\(Self.id)", "https://open.spotify.com/playlist/\(Self.id)?si=x"] {
      let link = try #require(SpotifyLink.parse(text))
      #expect(SpotifyLink.parse(link.stored) == link)
    }
  }

  @Test(
    arguments: [
      "",
      "   ",
      "open.spotify.com/album/AbCdEf0123456789xyzXYZ",  // no scheme
      "http://open.spotify.com/album/AbCdEf0123456789xyzXYZ",  // not https
      "https://spotify.com/album/AbCdEf0123456789xyzXYZ",
      "https://open.spotify.com.evil.example/album/AbCdEf0123456789xyzXYZ",
      "https://evil.example/open.spotify.com/album/AbCdEf0123456789xyzXYZ",
      "https://user@open.spotify.com/album/AbCdEf0123456789xyzXYZ",
      "https://open.spotify.com:8443/album/AbCdEf0123456789xyzXYZ",
      "https://open.spotify.com/track/AbCdEf0123456789xyzXYZ",  // a track is not an album
      "https://open.spotify.com/artist/AbCdEf0123456789xyzXYZ",
      "https://open.spotify.com/album/",
      "https://open.spotify.com/album",
      "https://open.spotify.com/album/short",
      "https://open.spotify.com/album/AbCdEf0123456789xyzXYZZ",  // too long
      "https://open.spotify.com/album/AbCdEf0123456789xyz!Z",
      "https://open.spotify.com/album/AbCdEf0123456789xyzXYZ/extra",
      "https://open.spotify.com/user/someone/playlist/AbCdEf0123456789xyzXYZ",
      "spotify:track:AbCdEf0123456789xyzXYZ",
      "spotify:user:someone:playlist:AbCdEf0123456789xyzXYZ",
      "spotify:album:short",
      "spotify:album:AbCdEf0123456789xyzXYZ:more",
      "javascript:alert(1)",
      "https://open.spotify.com/album/AbCdEf0123456789xyzXYZ https://open.spotify.com/album/AbCdEf0123456789xyzXYZ",
      "Listen on Spotify: https://open.spotify.com/album/AbCdEf0123456789xyzXYZ",
    ])
  func rejectsEverythingElse(_ text: String) {
    #expect(SpotifyLink.parse(text) == nil)
  }

  @Test func opensTheAppURIWhenSpotifyIsInstalledElseTheWebLink() throws {
    let link = try #require(SpotifyLink.parse("https://open.spotify.com/album/\(Self.id)?si=x"))
    #expect(link.openURL(spotifyInstalled: true).absoluteString == "spotify:album:\(Self.id)")
    #expect(
      link.openURL(spotifyInstalled: false).absoluteString
        == "https://open.spotify.com/album/\(Self.id)")
  }
}

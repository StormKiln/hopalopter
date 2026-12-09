import Foundation

/// Where story content lives: a CDN base URL plus the shared audio key (`?k=`).
/// An empty `audioKey` (dev file URLs) produces URLs without a query.
public struct ContentEndpoint: Sendable, Equatable {
  public var cdnBase: URL
  public var audioKey: String

  public init(cdnBase: URL, audioKey: String) {
    self.cdnBase = cdnBase
    self.audioKey = audioKey
  }

  /// Unreserved characters only; everything else (including `+`, `/`, `=`, `&`) is escaped.
  private static let queryValueAllowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  public func url(for path: String) -> URL {
    var base = cdnBase.absoluteString
    if !base.hasSuffix("/") { base += "/" }
    let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
    let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relative
    var string = base + encoded
    if !audioKey.isEmpty {
      let value = audioKey.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed)
      string += "?k=" + (value ?? "")
    }
    guard let url = URL(string: string) else {
      assertionFailure("ContentEndpoint produced an invalid URL: \(string)")
      // Unreachable for percent-encoded input; keep the key rather than dropping it.
      return URL(fileURLWithPath: string)
    }
    return url
  }
}

public protocol ContentEndpointProvider: Sendable {
  func current() async -> ContentEndpoint?
}

#if DEBUG
  /// DEBUG helper: serves `App/Resources/DevContent` (copied into the bundle) via file URLs,
  /// with no key. Returns nil when the folder has no `catalog.json`.
  public struct DevContentEndpointProvider: ContentEndpointProvider {
    public var bundleSubdirectory: String
    private let bundle: Bundle

    public init(bundleSubdirectory: String = "DevContent", bundle: Bundle = .main) {
      self.bundleSubdirectory = bundleSubdirectory
      self.bundle = bundle
    }

    public func current() async -> ContentEndpoint? {
      guard
        let root = bundle.resourceURL?
          .appendingPathComponent(bundleSubdirectory, isDirectory: true),
        FileManager.default.fileExists(atPath: root.appendingPathComponent("catalog.json").path)
      else { return nil }
      return ContentEndpoint(cdnBase: root, audioKey: "")
    }
  }
#endif

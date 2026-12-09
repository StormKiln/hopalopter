import Foundation
import MWPCore
import Observation

/// Loads the catalog: cached copy first (instant), then refreshes from the endpoint.
/// A failed refresh keeps the current index and cache.
@MainActor @Observable public final class CatalogStore {
  public private(set) var index: CatalogIndex?
  /// Short, user-facing message; nil when the last load succeeded.
  public private(set) var lastError: String?
  /// Technical detail for debugging (not for display).
  public private(set) var lastErrorDetail: String?
  /// `version` of the catalog behind `index`.
  public private(set) var catalogVersion: Int?

  static let refreshFailedMessage = "Couldn't refresh stories. Showing saved list."
  static let noStoriesMessage = "No stories yet."

  @ObservationIgnored private let provider: any ContentEndpointProvider
  @ObservationIgnored private let cacheFile: URL
  @ObservationIgnored private let session: URLSession
  @ObservationIgnored private var endpoint: ContentEndpoint?

  public init(
    provider: any ContentEndpointProvider, cacheDirectory: URL, session: URLSession = .shared
  ) {
    self.provider = provider
    self.cacheFile = cacheDirectory.appendingPathComponent("catalog.json")
    self.session = session
  }

  @ObservationIgnored private var inFlight: Task<Void, Never>?
  @ObservationIgnored private var loadGeneration = 0

  /// Concurrent calls share one load: a second caller awaits the in-flight one.
  public func load() async {
    if let inFlight {
      await inFlight.value
      return
    }
    loadGeneration += 1
    let generation = loadGeneration
    // The task clears `inFlight` itself, before it completes, so no awaiter can ever resume
    // to find a finished task still registered, and an owner can't clobber a newer load.
    let task = Task {
      await performLoad()
      if loadGeneration == generation { inFlight = nil }
    }
    inFlight = task
    await task.value
  }

  /// Re-asks the provider (the endpoint or audio key changed) and reloads the catalog.
  /// Coalesced with `load()`: if one is in flight, it finishes first, then a fresh load runs so
  /// the new key is used.
  public func reloadEndpoint() async {
    if let inFlight { await inFlight.value }
    await load()
  }

  private func performLoad() async {
    if index == nil { loadCache() }
    guard let endpoint = await provider.current() else {
      self.endpoint = nil
      if index == nil {
        setError(Self.noStoriesMessage, detail: "no content endpoint")
      } else {
        setError(Self.refreshFailedMessage, detail: "no content endpoint")
      }
      return
    }
    self.endpoint = endpoint
    await refresh(from: endpoint)
  }

  public func artworkURL(_ path: String?) -> URL? {
    guard let path, !path.isEmpty, let endpoint else { return nil }
    return endpoint.url(for: path)
  }

  private func loadCache() {
    guard let data = try? Data(contentsOf: cacheFile) else { return }
    do {
      apply(try Catalog.decode(from: data))
    } catch {
      try? FileManager.default.removeItem(at: cacheFile)
    }
  }

  private func refresh(from endpoint: ContentEndpoint) async {
    do {
      let (data, response) = try await session.data(from: endpoint.url(for: "catalog.json"))
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw FetchError.status(http.statusCode)
      }
      let catalog = try Catalog.decode(from: data)
      // Never downgrade; an equal version is a no-op.
      if index == nil || catalog.version > (catalogVersion ?? Int.min) {
        apply(catalog)
        try? writeCache(data)
      }
      lastError = nil
      lastErrorDetail = nil
    } catch {
      setError(Self.refreshFailedMessage, detail: "\(error)")
    }
  }

  private func apply(_ catalog: Catalog) {
    index = CatalogIndex(catalog)
    catalogVersion = catalog.version
  }

  private func writeCache(_ data: Data) throws {
    try FileManager.default.createDirectory(
      at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: cacheFile, options: .atomic)
  }

  private func setError(_ message: String, detail: String) {
    lastError = message
    lastErrorDetail = detail
  }

  private enum FetchError: Error, CustomStringConvertible {
    case status(Int)
    var description: String {
      switch self {
      case .status(let code): "HTTP \(code)"
      }
    }
  }
}

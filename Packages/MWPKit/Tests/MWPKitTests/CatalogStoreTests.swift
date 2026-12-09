import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// URLProtocol stub: serves canned responses keyed by URL, records request order.
final class StubProtocol: URLProtocol, @unchecked Sendable {
  struct Reply {
    var status: Int
    var body: Data
  }
  // Global state (URLProtocol is instantiated by URLSession, so it can't be injected); every
  // access goes through `lock`, and the suite is `.serialized` so tests don't share replies.
  nonisolated(unsafe) static var replies: [URL: Reply] = [:]
  nonisolated(unsafe) static var requests: [URL] = []
  private static let lock = NSLock()

  static func reset(_ r: [URL: Reply] = [:]) {
    lock.withLock {
      replies = r
      requests = []
    }
  }

  static func recorded() -> [URL] { lock.withLock { requests } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let url = request.url!
    let reply = Self.lock.withLock { () -> Reply? in
      Self.requests.append(url)
      return Self.replies[url]
    }
    guard let reply else {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      return
    }
    let resp = HTTPURLResponse(
      url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: reply.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

struct FixedProvider: ContentEndpointProvider {
  var endpoint: ContentEndpoint?
  func current() async -> ContentEndpoint? { endpoint }
}

let cdn = URL(string: "https://cdn.example.com/")!
let endpoint = ContentEndpoint(cdnBase: cdn, audioKey: "a b+c/=")
let catalogURL = endpoint.url(for: "catalog.json")

func fixtureData() throws -> Data {
  let url = try #require(Bundle.module.url(forResource: "catalog", withExtension: "json"))
  return try Data(contentsOf: url)
}

func versioned(_ data: Data, to version: Int) throws -> Data {
  var obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  obj["version"] = version
  return try JSONSerialization.data(withJSONObject: obj)
}

func tempDir() -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

func ephemeralSession() -> URLSession {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.protocolClasses = [StubProtocol.self]
  return URLSession(configuration: cfg)
}

@Suite(.serialized) @MainActor struct CatalogStoreTests {
  @Test func urlEncodesKeyAndPath() {
    let url = endpoint.url(for: "legends/s1/e 01.m4a")
    let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    #expect(comps.percentEncodedPath == "/legends/s1/e%2001.m4a")
    #expect(comps.queryItems?.first(where: { $0.name == "k" })?.value == "a b+c/=")
    // Reserved characters in the key must not survive raw in the query string.
    #expect(!url.absoluteString.contains("k=a b"))
    #expect(!(comps.percentEncodedQuery ?? "").contains("+"))
  }

  @Test func emptyKeyHasNoQuery() {
    let dev = ContentEndpoint(cdnBase: URL(fileURLWithPath: "/tmp/dev/"), audioKey: "")
    let url = dev.url(for: "catalog.json")
    #expect(url.query == nil)
    #expect(url.isFileURL)
    #expect(url.lastPathComponent == "catalog.json")
  }

  @Test func decodesBackendFixture() throws {
    let catalog = try Catalog.decode(from: try fixtureData())
    let index = CatalogIndex(catalog)
    #expect(index.episode("legends-s1-e01") != nil)
  }

  @Test func cacheThenRefreshOrder() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // Cache holds version 1; network serves version 2.
    try fixtureData().write(to: dir.appendingPathComponent("catalog.json"))
    let v2 = try versioned(try fixtureData(), to: 2)
    StubProtocol.reset([catalogURL: .init(status: 200, body: v2)])

    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    #expect(store.index == nil)
    await store.load()
    #expect(store.index != nil)
    #expect(store.lastError == nil)
    #expect(store.catalogVersion == 2)
    #expect(StubProtocol.recorded() == [catalogURL])
    // Cache was rewritten with the refreshed (v2) bytes.
    let cached = try Catalog.decode(
      from: Data(contentsOf: dir.appendingPathComponent("catalog.json")))
    #expect(cached.version == 2)
  }

  @Test func cacheIsLoadedBeforeNetworkRefresh() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try fixtureData().write(to: dir.appendingPathComponent("catalog.json"))
    StubProtocol.reset()
    @MainActor final class Box {
      var store: CatalogStore?
      var seen: Bool?
    }
    let box = Box()
    struct Probe: ContentEndpointProvider {
      var box: Box
      func current() async -> ContentEndpoint? {
        await MainActor.run { box.seen = box.store?.index != nil }
        return endpoint
      }
    }
    let store = CatalogStore(
      provider: Probe(box: box), cacheDirectory: dir, session: ephemeralSession())
    box.store = store
    await store.load()
    #expect(box.seen == true)
  }

  @Test func cacheServesWhenOffline() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try fixtureData().write(to: dir.appendingPathComponent("catalog.json"))
    StubProtocol.reset()  // every request fails
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    #expect(store.index?.episode("legends-s1-e01") != nil)
    #expect(store.lastError == "Couldn't refresh stories. Showing saved list.")
    #expect(store.lastErrorDetail != nil)
  }

  @Test func non2xxKeepsIndexAndSetsError() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    #expect(store.index != nil)
    StubProtocol.reset([catalogURL: .init(status: 503, body: Data())])
    await store.load()
    #expect(store.index?.episode("legends-s1-e01") != nil)
    #expect(store.lastError == "Couldn't refresh stories. Showing saved list.")
    #expect(store.lastErrorDetail?.contains("503") == true)
  }

  @Test func garbageResponseKeepsIndexAndCache() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    StubProtocol.reset([catalogURL: .init(status: 200, body: Data("nope".utf8))])
    await store.load()
    #expect(store.index != nil)
    #expect(store.lastError != nil)
    let cached = try Catalog.decode(
      from: Data(contentsOf: dir.appendingPathComponent("catalog.json")))
    #expect(cached.version == 1)
  }

  @Test func sameVersionDoesNotReplaceIndex() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    #expect(store.catalogVersion == 1)
    let cacheFile = dir.appendingPathComponent("catalog.json")
    func mtime() throws -> Date {
      try #require(
        try FileManager.default.attributesOfItem(atPath: cacheFile.path)[.modificationDate] as? Date
      )
    }
    let before = try mtime()
    try await Task.sleep(for: .milliseconds(1100))
    await store.load()
    #expect(store.catalogVersion == 1)
    #expect(store.lastError == nil)
    #expect(try mtime() == before)
  }

  @Test func concurrentLoadsCoalesce() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    async let a: Void = store.load()
    async let b: Void = store.load()
    _ = await (a, b)
    #expect(StubProtocol.recorded().count == 1)
    #expect(store.index != nil)
  }

  @Test func olderVersionNeverReplacesNewerIndex() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let v2 = try versioned(try fixtureData(), to: 2)
    StubProtocol.reset([catalogURL: .init(status: 200, body: v2)])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    #expect(store.catalogVersion == 2)
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])  // v1
    await store.load()
    #expect(store.catalogVersion == 2)
    let cached = try Catalog.decode(
      from: Data(contentsOf: dir.appendingPathComponent("catalog.json")))
    #expect(cached.version == 2)
  }

  @Test func nilEndpointWithCachedIndexReportsRefreshFailure() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try fixtureData().write(to: dir.appendingPathComponent("catalog.json"))
    let store = CatalogStore(
      provider: FixedProvider(endpoint: nil), cacheDirectory: dir, session: ephemeralSession())
    await store.load()
    #expect(store.index != nil)
    #expect(store.lastError == "Couldn't refresh stories. Showing saved list.")
  }

  @Test func corruptCacheIsIgnoredAndDeleted() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let cacheFile = dir.appendingPathComponent("catalog.json")
    try Data("{bad".utf8).write(to: cacheFile)
    StubProtocol.reset()  // offline
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    await store.load()
    #expect(store.index == nil)
    #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
  }

  @Test func nilEndpointSaysNoStories() async throws {
    let dir = tempDir()
    let store = CatalogStore(
      provider: FixedProvider(endpoint: nil), cacheDirectory: dir, session: ephemeralSession())
    await store.load()
    #expect(store.index == nil)
    #expect(store.lastError == "No stories yet.")
  }

  @Test func artworkURLUsesEndpoint() async throws {
    let dir = tempDir()
    StubProtocol.reset([catalogURL: .init(status: 200, body: try fixtureData())])
    let store = CatalogStore(
      provider: FixedProvider(endpoint: endpoint), cacheDirectory: dir,
      session: ephemeralSession())
    #expect(store.artworkURL("art/x.jpg") == nil)
    await store.load()
    #expect(store.artworkURL(nil) == nil)
    #expect(store.artworkURL("art/x.jpg") == endpoint.url(for: "art/x.jpg"))
  }

  @Test func devProviderNilWithoutCatalog() async {
    let provider = DevContentEndpointProvider(bundleSubdirectory: "DoesNotExist")
    #expect(await provider.current() == nil)
  }
}

import Foundation
import MWPCore
import Testing

@testable import MWPKit

private func creds(device: String, key: String = "k1") -> SyncCredentials {
  SyncCredentials(
    apiBase: URL(string: "https://api.example.com/prod")!, familyId: "fam", deviceId: device,
    token: "TOK", cdnBase: URL(string: "https://cdn.example.com/")!, audioKey: key, cursor: 0,
    lastSyncedAt: nil)
}

@Suite struct DeviceIdProviderTests {
  @MainActor @Test func localUntilPaired() {
    let store = MemoryCredentialsStore(.notPaired)
    let p = DeviceIdProvider(local: "local", credentials: store)
    #expect(p.resolve() == "local")
    store.set(.paired(creds(device: "server")))
    #expect(p.resolve() == "server")
  }

  @MainActor @Test func didPairUpdatesImmediately() {
    let store = MemoryCredentialsStore(.unavailable)  // Keychain not (yet) readable
    let p = DeviceIdProvider(local: "local", credentials: store)
    #expect(p.resolve() == "local")
    p.didPair(deviceId: "server")
    #expect(p.resolve() == "server")
  }

  @MainActor @Test func unavailableUsesLastKnownPairedElseLocal() {
    let store = MemoryCredentialsStore(.unavailable)
    let p = DeviceIdProvider(local: "local", credentials: store)
    #expect(p.resolve() == "local")
    store.set(.paired(creds(device: "server")))
    #expect(p.resolve() == "server")
    store.set(.unavailable)
    #expect(p.resolve() == "server")
    store.set(.notPaired)  // disconnected
    #expect(p.resolve() == "local")
  }

  @MainActor @Test func profileWritesUseTheCurrentIdEachTime() async throws {
    var id = "one"
    let outbox = InMemoryOutbox()
    let svc = ProfileService(
      store: InMemoryFamilyStore(), outbox: outbox, deviceId: { id },
      clock: SystemClock())
    let p = try await svc.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    #expect(p.deviceId == "one")
    id = "two"
    var edited = p
    edited.name = "Ivy B"
    try await svc.update(edited)
    try await svc.refresh()
    #expect(svc.profiles.first?.deviceId == "two")
    id = "three"
    try await svc.delete(id: p.id)
    // Tombstones aren't readable from the store; the queued op carries the stamped id.
    let last = try #require(try await outbox.pending(limit: .max).last?.op)
    guard case .profile(let tombstone) = last else {
      Issue.record("expected a profile op")
      return
    }
    #expect(tombstone.deleted)
    #expect(tombstone.deviceId == "three")
  }
}

@Suite struct NetworkContentEndpointProviderTests {
  @Test func nilWhenNotPaired() async {
    let p = NetworkContentEndpointProvider(credentials: MemoryCredentialsStore(.notPaired))
    #expect(await p.current() == nil)
  }

  @Test func returnsCredentialsEndpointAndFollowsSave() async throws {
    let store = MemoryCredentialsStore(.paired(creds(device: "d", key: "k1")))
    let p = NetworkContentEndpointProvider(credentials: store)
    #expect(
      await p.current()
        == ContentEndpoint(cdnBase: URL(string: "https://cdn.example.com/")!, audioKey: "k1"))
    try store.save(creds(device: "d", key: "k2"))
    #expect(await p.current()?.audioKey == "k2")
  }

  @Test func didChangeOverridesUntilNextLoad() async {
    let store = MemoryCredentialsStore(.paired(creds(device: "d", key: "k1")))
    let p = NetworkContentEndpointProvider(credentials: store)
    _ = await p.current()
    store.set(.unavailable)
    #expect(await p.current()?.audioKey == "k1")  // last cached
    p.didChange(endpoint: ContentEndpoint(cdnBase: URL(string: "https://c2/")!, audioKey: "k3"))
    #expect(await p.current()?.audioKey == "k3")
  }

  @Test func unavailableWithNothingCachedIsNil() async {
    let p = NetworkContentEndpointProvider(credentials: MemoryCredentialsStore(.unavailable))
    #expect(await p.current() == nil)
  }

  @Test func compositeReturnsFirstNonNil() async {
    let e1 = ContentEndpoint(cdnBase: URL(string: "https://one/")!, audioKey: "1")
    let e2 = ContentEndpoint(cdnBase: URL(string: "https://two/")!, audioKey: "2")
    #expect(
      await CompositeContentEndpointProvider([
        FixedProvider(endpoint: e1), FixedProvider(endpoint: e2),
      ])
      .current() == e1)
    #expect(
      await CompositeContentEndpointProvider([
        FixedProvider(endpoint: nil), FixedProvider(endpoint: e2),
      ])
      .current() == e2)
    #expect(await CompositeContentEndpointProvider([]).current() == nil)
    #expect(await CompositeContentEndpointProvider([FixedProvider(endpoint: nil)]).current() == nil)
  }
}

private final class MutableProvider: ContentEndpointProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var value: ContentEndpoint?
  init(_ e: ContentEndpoint?) { value = e }
  func set(_ e: ContentEndpoint?) { lock.withLock { value = e } }
  func current() async -> ContentEndpoint? { lock.withLock { value } }
}

// Extends CatalogStoreTests so it shares that suite's serialisation (StubProtocol is global).
extension CatalogStoreTests {
  @Test func usesNewKeyAfterReloadEndpoint() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let e1 = ContentEndpoint(cdnBase: cdn, audioKey: "old")
    let e2 = ContentEndpoint(cdnBase: cdn, audioKey: "new")
    let data = try fixtureData()
    StubProtocol.reset([
      e1.url(for: "catalog.json"): .init(status: 200, body: data),
      e2.url(for: "catalog.json"): .init(status: 200, body: data),
    ])
    let provider = MutableProvider(e1)
    let store = CatalogStore(provider: provider, cacheDirectory: dir, session: ephemeralSession())
    await store.load()
    #expect(StubProtocol.recorded().last?.query == "k=old")
    provider.set(e2)
    await store.reloadEndpoint()
    #expect(StubProtocol.recorded().last?.query == "k=new")
    #expect(store.index != nil)
    #expect(store.lastError == nil)
    let art = try #require(store.artworkURL("a.jpg"))
    #expect(art.query == "k=new")
  }

  @Test func reloadDuringInFlightLoadCoalescesAndEndsOnNewestEndpoint() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let e1 = ContentEndpoint(cdnBase: cdn, audioKey: "old")
    let e2 = ContentEndpoint(cdnBase: cdn, audioKey: "new")
    let data = try fixtureData()
    StubProtocol.reset([
      e1.url(for: "catalog.json"): .init(status: 200, body: data),
      e2.url(for: "catalog.json"): .init(status: 200, body: data),
    ])
    let provider = GatedProvider(e1)
    let store = CatalogStore(provider: provider, cacheDirectory: dir, session: ephemeralSession())
    let first = Task { await store.load() }
    await provider.waitUntilFirstCallBlocked()
    provider.set(e2)
    let reload = Task { await store.reloadEndpoint() }
    let concurrent = Task { await store.load() }
    try await Task.sleep(for: .milliseconds(20))
    provider.openGate()
    await first.value
    await reload.value
    await concurrent.value
    let requests = StubProtocol.recorded()
    // One fetch for the in-flight load (old key) and exactly one for the reload; the concurrent
    // load() joins it rather than starting a third.
    #expect(requests.map(\.query) == ["k=old", "k=new"])
    #expect(store.artworkURL("a.jpg")?.query == "k=new")
  }
}

/// First `current()` call blocks until `openGate()`; it returns the endpoint set at that moment
/// of the *call* (so an in-flight load keeps the old key), later calls return the latest value.
private final class GatedProvider: ContentEndpointProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var value: ContentEndpoint
  private var calls = 0
  private var gate: CheckedContinuation<Void, Never>?
  private var gateOpen = false
  init(_ e: ContentEndpoint) { value = e }
  func set(_ e: ContentEndpoint) { lock.withLock { value = e } }
  func openGate() {
    let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      gateOpen = true
      defer { gate = nil }
      return gate
    }
    c?.resume()
  }
  func waitUntilFirstCallBlocked() async {
    for _ in 0..<2000 {
      if lock.withLock({ calls >= 1 }) { return }
      try? await Task.sleep(for: .milliseconds(1))
    }
  }
  func current() async -> ContentEndpoint? {
    let (isFirst, snapshot) = lock.withLock { () -> (Bool, ContentEndpoint) in
      calls += 1
      return (calls == 1, value)
    }
    if isFirst {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let resumeNow = lock.withLock { () -> Bool in
          if gateOpen { return true }
          gate = c
          return false
        }
        if resumeNow { c.resume() }
      }
    }
    return snapshot
  }
}

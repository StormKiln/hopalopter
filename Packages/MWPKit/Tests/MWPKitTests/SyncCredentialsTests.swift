import Foundation
import Testing

@testable import MWPKit

private final class MemStore: KeyValueSecureStore, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: String] = [:]
  var failWrites = false
  var failReads = false
  func read(account: String) -> SecureReadResult {
    lock.withLock {
      if failReads { return .failure }
      return items[account].map { .found($0) } ?? .notFound
    }
  }
  func write(_ value: String, account: String) -> Bool {
    lock.withLock {
      if failWrites { return false }
      items[account] = value
      return true
    }
  }
  func delete(account: String) -> Bool {
    lock.withLock {
      items[account] = nil
      return true
    }
  }
  func raw(_ account: String) -> String? { lock.withLock { items[account] } }
  func seed(_ v: String, account: String) { lock.withLock { items[account] = v } }
}

@Suite struct SyncCredentialsTests {
  private func sample() -> SyncCredentials {
    SyncCredentials(
      apiBase: URL(string: "https://x.example.com/prod")!, familyId: "fam", deviceId: "dev",
      token: "SECRET-TOKEN", cdnBase: URL(string: "https://cdn.example.com")!, audioKey: "key",
      cursor: 42, lastSyncedAt: Date(timeIntervalSince1970: 1_800_000_000))
  }

  @Test func roundTripsAndClears() throws {
    let mem = MemStore()
    let store = KeychainSyncCredentialsStore(store: mem)
    #expect(store.load() == .notPaired)
    try store.save(sample())
    #expect(store.load() == .paired(sample()))
    #expect(mem.raw("sync-credentials") != nil)
    store.clear()
    #expect(store.load() == .notPaired)
    #expect(mem.raw("sync-credentials") == nil)
  }

  @Test func saveOverwritesAndNilLastSynced() throws {
    let store = KeychainSyncCredentialsStore(store: MemStore())
    var c = sample()
    c.lastSyncedAt = nil
    try store.save(c)
    c.cursor = 99
    try store.save(c)
    guard case .paired(let loaded) = store.load() else {
      Issue.record("not paired")
      return
    }
    #expect(loaded.cursor == 99)
    #expect(loaded.lastSyncedAt == nil)
  }

  @Test func saveThrowsWhenWriteFails() {
    let mem = MemStore()
    mem.failWrites = true
    #expect(throws: (any Error).self) {
      try KeychainSyncCredentialsStore(store: mem).save(sample())
    }
  }

  @Test func corruptItemLoadsAsUnavailable() {
    let mem = MemStore()
    mem.seed("{not json", account: "sync-credentials")
    #expect(KeychainSyncCredentialsStore(store: mem).load() == .unavailable)
  }

  @Test func readFailureLoadsAsUnavailable() {
    let mem = MemStore()
    mem.failReads = true
    #expect(KeychainSyncCredentialsStore(store: mem).load() == .unavailable)
  }

  @Test func descriptionNeverContainsToken() {
    #expect(!"\(sample())".contains("SECRET-TOKEN"))
    #expect(!String(reflecting: sample()).contains("SECRET-TOKEN"))
  }
}

import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// The first launch after listeners got a kind reads the family's changes again, once, so a kind
/// an older build read past (and dropped) comes back. It runs once per install.
@Suite struct RereadForListenerKindsTests {
  private func defaults() -> UserDefaults {
    UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
  }

  private func paired(cursor: Int) -> MemoryCredentialsStore {
    MemoryCredentialsStore(
      SyncCredentials(
        apiBase: URL(string: "https://api.example.com/prod")!, familyId: "fam", deviceId: "dev",
        token: "tok", cdnBase: URL(string: "https://cdn.example.com")!, audioKey: "k",
        cursor: cursor, lastSyncedAt: nil))
  }

  @Test func rewindsAPairedDeviceOnceAndOnlyOnce() {
    let d = defaults()
    let store = paired(cursor: 42)
    #expect(RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 0)

    // The sync that follows moves the cursor on; the next launch leaves it alone.
    var moved = store.current!
    moved.cursor = 57
    try? store.save(moved)
    #expect(!RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 57)
  }

  @Test func keepsTheRestOfTheCredentials() {
    let store = paired(cursor: 9)
    _ = RereadForListenerKinds.runOnce(defaults: defaults(), credentials: store)
    #expect(store.current?.token == "tok")
    #expect(store.current?.deviceId == "dev")
    #expect(store.current?.familyId == "fam")
  }

  /// Nothing to rewind: pairing later starts from the beginning. It is not tried again.
  @Test func anUnpairedDeviceHasNothingToRewindAndIsDone() {
    let d = defaults()
    #expect(!RereadForListenerKinds.runOnce(defaults: d, credentials: MemoryCredentialsStore()))
    let store = paired(cursor: 42)
    #expect(!RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 42)  // paired since: not this install's upgrade
  }

  /// The Keychain could not be read: it is not known whether this device is paired, so the
  /// reread is tried again at the next launch.
  @Test func anUnreadableKeychainTriesAgainNextLaunch() {
    let d = defaults()
    #expect(
      !RereadForListenerKinds.runOnce(
        defaults: d, credentials: MemoryCredentialsStore(.unavailable)))
    let store = paired(cursor: 5)
    #expect(RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 0)
  }

  @Test func aFailedSaveTriesAgainNextLaunch() {
    let d = defaults()
    let store = paired(cursor: 5)
    store.failNextSaves(1)
    #expect(!RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 5)
    #expect(RereadForListenerKinds.runOnce(defaults: d, credentials: store))
    #expect(store.current?.cursor == 0)
  }
}

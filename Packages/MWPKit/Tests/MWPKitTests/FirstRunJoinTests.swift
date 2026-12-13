import Foundation
import Testing

@testable import MWPKit

struct FirstRunJoinTests {
  private let paired = SyncCredentialsLoad.paired(
    SyncCredentials(
      apiBase: URL(string: "https://api.example.com")!, familyId: "f", deviceId: "d", token: "t",
      cdnBase: URL(string: "https://cdn.example.com")!, audioKey: "k", cursor: 0,
      lastSyncedAt: nil))

  @Test func showsOnAFreshDeviceOnly() {
    #expect(FirstRunJoin.shouldShow(credentials: .notPaired, hasListeners: false, dismissed: false))
    #expect(!FirstRunJoin.shouldShow(credentials: paired, hasListeners: false, dismissed: false))
    #expect(
      !FirstRunJoin.shouldShow(credentials: .notPaired, hasListeners: true, dismissed: false))
    // An unreadable Keychain says nothing about being new.
    #expect(
      !FirstRunJoin.shouldShow(credentials: .unavailable, hasListeners: false, dismissed: false))
    // A device that was in a family and was disconnected still holds that family's data.
    #expect(
      !FirstRunJoin.shouldShow(
        credentials: .notPaired, owner: "fam", hasListeners: false, dismissed: false))
  }

  @Test func staysAwayOnceDismissed() {
    let d = UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
    #expect(!FirstRunJoin.isDismissed(d))
    FirstRunJoin.dismiss(d)
    #expect(FirstRunJoin.isDismissed(d))
    #expect(
      !FirstRunJoin.shouldShow(
        credentials: .notPaired, hasListeners: false, dismissed: FirstRunJoin.isDismissed(d)))
  }

  @Test func saysHonestlyWhatWorksWithoutPairing() {
    #expect(FirstRunJoin.honesty.contains("can't play"))
    #expect(FirstRunJoin.grownUps.hasPrefix("Grown-ups get the code"))
    #expect(!FirstRunJoin.explanation.contains("code"))  // said once, on the card
  }
}

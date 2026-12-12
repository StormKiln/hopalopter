import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// What "Start kid mode" does with the listeners there are: only kids are offered, one kid
/// starts at once, none explains itself.
@Suite struct KidModeStartTests {
  private func profile(
    _ id: String, _ kind: ListenerKind, order: Int = 0, deleted: Bool = false
  ) -> Profile {
    Profile(
      id: id, name: id.capitalized, avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"),
      sortOrder: order, updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d",
      deleted: deleted, kind: kind)
  }

  @Test func aChooserListsOnlyTheKidsInOrder() {
    let start = KidModeStart(profiles: [
      profile("ivy", .kid), profile("mum", .grownUp), profile("theo", .kid),
      profile("dad", .grownUp),
    ])
    guard case .choose(let kids) = start else {
      Issue.record("expected a chooser, got \(start)")
      return
    }
    #expect(kids.map(\.id) == ["ivy", "theo"])
  }

  @Test func exactlyOneKidStartsAtOnce() {
    let start = KidModeStart(profiles: [
      profile("mum", .grownUp), profile("ivy", .kid), profile("dad", .grownUp),
    ])
    #expect(start == .one(profile("ivy", .kid)))
    #expect(start.profileToStartNow == "ivy")
  }

  @Test func noKidsExplainsAndStartsNothing() {
    let start = KidModeStart(profiles: [profile("mum", .grownUp), profile("dad", .grownUp)])
    #expect(start == .noKids)
    #expect(start.profileToStartNow == nil)
    #expect(!start.canStart)
    #expect(KidModeStart.noKidsMessage == "Mark a listener as a kid to use kid mode")
  }

  @Test func noListenersAtAllIsNoKids() {
    #expect(KidModeStart(profiles: []) == .noKids)
  }

  @Test func aDeletedKidIsNotOffered() {
    let start = KidModeStart(profiles: [
      profile("ivy", .kid, deleted: true), profile("theo", .kid), profile("mum", .grownUp),
    ])
    #expect(start == .one(profile("theo", .kid)))
  }

  /// A kind from a newer build is not a grown-up, so the listener is offered like a kid.
  @Test func anUnknownKindIsOffered() {
    var teen = profile("teen", .kid)
    teen.kind = ListenerKind(rawValue: "teen")
    #expect(KidModeStart(profiles: [teen, profile("mum", .grownUp)]) == .one(teen))
  }

  @Test func twoOrMoreKidsNeedAChoice() {
    let start = KidModeStart(profiles: [profile("ivy", .kid), profile("theo", .kid)])
    #expect(start.canStart)
    #expect(start.profileToStartNow == nil)
  }

  /// A listener with no stored kind is a kid, so kid mode lists them and nobody vanishes.
  @Test func aProfileFromBeforeKindsIsOffered() throws {
    let json = Data(
      ##"{"id":"old","name":"Old","avatar":{"symbol":"🐰","colorHex":"#F6D6E1"},"sortOrder":0,"updatedAt":"2026-12-07T19:00:00.000Z","deviceId":"d","deleted":false}"##
        .utf8)
    let old = try SyncOp.decoder.decode(Profile.self, from: json)
    #expect(KidModeStart(profiles: [old, profile("mum", .grownUp)]) == .one(old))
  }

  @Test @MainActor func theFamilyListIsReadThroughTheWhoListeningModel() async throws {
    let service = ProfileService(
      store: InMemoryFamilyStore(), outbox: InMemoryOutbox(), deviceId: "dev",
      clock: FixedClock())
    let defaults = UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
    let m = WhoListeningModel(profiles: service, selection: ListenerSelection(defaults: defaults))
    #expect(m.kidModeStart == .noKids)
    let ivy = try await service.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
    _ = try await service.create(name: "Mum", symbol: "🦉", colorHex: "#F6D6E1", kind: .grownUp)
    try await m.refresh()
    #expect(m.kidModeStart == .one(ivy))
    _ = try await service.create(name: "Theo", symbol: "🐻", colorHex: "#D5E6F7")
    try await m.refresh()
    guard case .choose(let kids) = m.kidModeStart else {
      Issue.record("expected a chooser")
      return
    }
    #expect(kids.map(\.name) == ["Ivy", "Theo"])
  }
}

private struct FixedClock: WallClock {
  func now() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }
}

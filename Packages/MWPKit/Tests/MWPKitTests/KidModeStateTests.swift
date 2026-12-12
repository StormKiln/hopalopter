import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// Kid mode state: off, or on for one profile. While on, the device's listener selection is
/// that profile and cannot be changed; the state is per device and never reaches sync.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct KidModeStateTests {
  private let ivy = "11111111-0000-0000-0000-000000000001"
  private let theo = "22222222-0000-0000-0000-000000000002"
  private let mum = "33333333-0000-0000-0000-000000000003"

  /// A grown-up check that has been passed: what entering and leaving kid mode require.
  private var open: GrownUpGate {
    var gate = GrownUpGate()
    gate.unlock()
    return gate
  }

  private func defaults() -> UserDefaults {
    UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!
  }

  private func profile(_ id: String, _ order: Int, deleted: Bool = false) -> Profile {
    Profile(
      id: id, name: id, avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"), sortOrder: order,
      updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d", deleted: deleted)
  }

  private func family(deleted: Set<String> = []) -> [Profile] {
    [ivy, theo, mum].enumerated().map { profile($1, $0, deleted: deleted.contains($1)) }
  }

  /// A selection with all three profiles known and kid mode on for `kid`.
  private func inKidMode(_ kid: String, grownUps: [String] = [], defaults d: UserDefaults? = nil)
    -> (ListenerSelection, UserDefaults)
  {
    let d = d ?? defaults()
    let s = ListenerSelection(defaults: d)
    s.reconcile(with: family())
    for id in grownUps { s.toggle(id) }
    #expect(s.enterKidMode(profileId: kid, gate: open))
    return (s, d)
  }

  // MARK: The state

  @Test func startsOff() {
    let state = KidModeState(defaults: defaults())
    #expect(state.mode == .off)
    #expect(!state.isOn)
    #expect(state.profileId == nil)
    #expect(!state.removedNoticePending)
  }

  @Test func enterAndExitPersistPerDevice() {
    let d = defaults()
    let state = KidModeState(defaults: d)
    state.enter(profileId: ivy)
    #expect(state.mode == .on(profileId: ivy))
    #expect(state.profileId == ivy)
    #expect(KidModeState(defaults: d).mode == .on(profileId: ivy))
    state.exit()
    #expect(state.mode == .off)
    #expect(KidModeState(defaults: d).mode == .off)
  }

  @Test func anEmptySavedIdIsOff() {
    let d = defaults()
    d.set("", forKey: KidModeState.defaultsKey)
    #expect(KidModeState(defaults: d).mode == .off)
  }

  // MARK: Acceptance: the selection cannot change

  @Test func theSelectionStaysTheKidWhateverIsToggled() {
    let (s, _) = inKidMode(ivy)
    #expect(s.selectedIds == [ivy])
    s.toggle(ivy)
    s.toggle(theo)
    s.toggle(mum)
    s.toggle(theo)
    #expect(s.selectedIds == [ivy])
    s.reconcile(with: family())
    #expect(s.selectedIds == [ivy])
  }

  @Test func kidModeReplacesAGrownUpSelection() {
    let (s, _) = inKidMode(theo, grownUps: [ivy, mum])
    #expect(s.selectedIds == [theo])
  }

  @Test func entryNeedsALiveKnownProfile() {
    let d = defaults()
    let s = ListenerSelection(defaults: d)
    #expect(!s.enterKidMode(profileId: ivy, gate: open))  // profiles not read yet
    s.reconcile(with: family(deleted: [theo]))
    #expect(!s.enterKidMode(profileId: theo, gate: open))  // deleted
    #expect(!s.enterKidMode(profileId: "nobody", gate: open))  // unknown
    #expect(!s.kidMode.isOn)
    #expect(s.selectedIds.isEmpty)
    #expect(s.enterKidMode(profileId: ivy, gate: open))
    #expect(s.kidMode.mode == .on(profileId: ivy))
  }

  // MARK: Acceptance: relaunch

  @Test func theStateIsRestoredByTheTimeTheSelectionExists() {
    let (_, d) = inKidMode(ivy, grownUps: [theo])
    // A new launch, before any profile has been read: already the kid, never the grown-ups.
    let relaunched = ListenerSelection(defaults: d)
    #expect(relaunched.kidMode.mode == .on(profileId: ivy))
    #expect(relaunched.selectedIds == [ivy])
    relaunched.reconcile(with: [], loaded: false)
    #expect(relaunched.selectedIds == [ivy])
    #expect(relaunched.kidMode.isOn)
  }

  @Test func leavingKidModeRestoresThePreviousGrownUpSelection() {
    let (s, d) = inKidMode(ivy, grownUps: [theo, mum])
    #expect(s.exitKidMode(gate: open))
    #expect(s.selectedIds == [theo, mum])
    #expect(ListenerSelection(defaults: d).selectedIds == [theo, mum])
  }

  @Test func leavingKidModeAfterARelaunchStillRestoresThePreviousSelection() {
    let (_, d) = inKidMode(ivy, grownUps: [mum])
    let relaunched = ListenerSelection(defaults: d)
    relaunched.reconcile(with: family())
    relaunched.exitKidMode(gate: open)
    #expect(relaunched.selectedIds == [mum])
  }

  @Test func kidModeNeverWritesTheGrownUpSelection() {
    let (s, d) = inKidMode(ivy, grownUps: [theo])
    s.toggle(mum)
    #expect(d.stringArray(forKey: ListenerSelection.defaultsKey) == [theo])
  }

  // MARK: Acceptance: the kid's profile is deleted

  @Test func aDeletedKidTurnsKidModeOffAndRestoresTheGrownUps() {
    let (s, d) = inKidMode(ivy, grownUps: [theo])
    s.reconcile(with: family(deleted: [ivy]))
    #expect(!s.kidMode.isOn)
    #expect(s.selectedIds == [theo])
    #expect(s.kidMode.removedNoticePending)
    #expect(KidModeState.removedMessage == "The listener for kid mode was removed")
    #expect(!KidModeState(defaults: d).isOn)
    #expect(KidModeState(defaults: d).removedNoticePending)
  }

  /// The kid's listener is marked a grown-up on another device: only deletion ends kid mode, so
  /// the child is not kicked out. (A relaunch keeps it too.)
  @Test func aKidMarkedAGrownUpDoesNotEndKidMode() {
    let (s, d) = inKidMode(ivy, grownUps: [theo])
    var changed = family()
    changed[0].kind = .grownUp
    s.reconcile(with: changed)
    #expect(s.kidMode.isOn)
    #expect(s.selectedIds == [ivy])
    #expect(!s.kidMode.removedNoticePending)
    let relaunched = ListenerSelection(defaults: d)
    relaunched.reconcile(with: changed)
    #expect(relaunched.kidMode.profileId == ivy)
  }

  @Test func aMissingKidTurnsKidModeOffToo() {
    let (s, _) = inKidMode(ivy)
    s.reconcile(with: [profile(theo, 0), profile(mum, 1)])
    #expect(!s.kidMode.isOn)
    #expect(s.selectedIds.isEmpty)
    #expect(s.kidMode.removedNoticePending)
  }

  @Test func theRemovalIsFoundWhenTheProfilesLoadAfterARelaunch() {
    let (_, d) = inKidMode(ivy, grownUps: [theo])
    let relaunched = ListenerSelection(defaults: d)
    relaunched.reconcile(with: [], loaded: false)
    #expect(relaunched.kidMode.isOn)
    relaunched.reconcile(with: family(deleted: [ivy]))
    #expect(!relaunched.kidMode.isOn)
    #expect(relaunched.selectedIds == [theo])
  }

  @Test func theGrownUpsAreAlsoPrunedWhileKidModeIsOn() {
    let (s, _) = inKidMode(ivy, grownUps: [theo, mum])
    s.reconcile(with: family(deleted: [theo]))
    #expect(s.selectedIds == [ivy])
    s.exitKidMode(gate: open)
    #expect(s.selectedIds == [mum])
  }

  @Test func theNoticeLastsUntilAGrownUpHasSeenIt() {
    let (s, d) = inKidMode(ivy)
    s.reconcile(with: family(deleted: [ivy]))
    s.reconcile(with: family(deleted: [ivy]))
    #expect(s.kidMode.removedNoticePending)
    s.kidMode.acknowledgeRemoved()
    #expect(!s.kidMode.removedNoticePending)
    #expect(!KidModeState(defaults: d).removedNoticePending)
  }

  @Test func startingKidModeAgainClearsTheNotice() {
    let (s, _) = inKidMode(ivy)
    s.reconcile(with: family(deleted: [ivy]))
    #expect(s.enterKidMode(profileId: theo, gate: open))
    #expect(!s.kidMode.removedNoticePending)
  }

  @Test func leavingKidModeOnPurposeLeavesNoNotice() {
    let (s, _) = inKidMode(ivy)
    s.exitKidMode(gate: open)
    #expect(!s.kidMode.removedNoticePending)
  }

  // MARK: Acceptance: the engine, and nothing for sync

  /// The engine follows the selection through `ListenerSync.action`, as `AppContainer` does.
  private func action(_ s: ListenerSelection, _ h: Harness) -> ListenerAction {
    ListenerSync.action(
      selected: s.selectedIds, engineListeners: h.engine.listeners, liveProfileIds: [a, b],
      profilesLoaded: true, storyLoaded: h.engine.current != nil)
  }

  @Test func theEngineMovesToTheKidAndStaysThereWhateverTheSelectionIsAskedToDo() async throws {
    let h = try await Harness()
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: [profile(a, 0), profile(b, 1)])
    s.toggle(a)
    s.toggle(b)
    await h.engine.play(
      episodeId: "legends-s1-e01", listeners: s.selectedIds, reason: .userSelected)
    #expect(h.engine.listeners == [a, b])

    #expect(s.enterKidMode(profileId: b, gate: open))
    #expect(action(s, h) == .change([b]))
    await h.engine.changeListeners(s.selectedIds)
    #expect(h.engine.listeners == [b])

    s.toggle(a)
    s.toggle(b)
    #expect(action(s, h) == .none)
    #expect(h.engine.listeners == [b])
  }

  /// No sync op and no outbox row: `KidModeState` and `ListenerSelection` have no store or
  /// outbox, so this holds by construction. What can be checked is where the state does live:
  /// per-device defaults, under its own key next to the grown-ups' selection.
  @Test func theStateLivesInDefaultsUnderItsOwnKey() {
    let d = defaults()
    let s = ListenerSelection(defaults: d)
    s.reconcile(with: family())
    s.toggle(theo)
    #expect(s.enterKidMode(profileId: ivy, gate: open))
    #expect(d.string(forKey: KidModeState.defaultsKey) == ivy)
    #expect(d.stringArray(forKey: ListenerSelection.defaultsKey) == [theo])
    let keys = Set(d.dictionaryRepresentation().keys.filter { $0.hasPrefix("mwp.") })
    #expect(keys == [ListenerSelection.defaultsKey, KidModeState.defaultsKey])
    s.reconcile(with: family(deleted: [ivy]))
    #expect(d.string(forKey: KidModeState.defaultsKey) == nil)
    #expect(d.bool(forKey: KidModeState.removedNoticeKey))
  }

  // MARK: Review decision: a gate on enter and exit

  @Test func enteringNeedsAnUnlockedGate() {
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: family())
    s.toggle(theo)
    #expect(!s.enterKidMode(profileId: ivy, gate: GrownUpGate()))  // never unlocked
    var lapsed = GrownUpGate()
    lapsed.unlock(until: .now.advanced(by: .seconds(-1)))
    #expect(!s.enterKidMode(profileId: ivy, gate: lapsed))  // ran out
    var locked = open
    locked.lock()
    #expect(!s.enterKidMode(profileId: ivy, gate: locked))  // locked again
    #expect(!s.kidMode.isOn)
    #expect(s.selectedIds == [theo])
    #expect(s.enterKidMode(profileId: ivy, gate: open))
  }

  @Test func leavingNeedsAnUnlockedGate() {
    let (s, _) = inKidMode(ivy, grownUps: [theo])
    #expect(!s.exitKidMode(gate: GrownUpGate()))
    #expect(s.kidMode.mode == .on(profileId: ivy))
    #expect(s.selectedIds == [ivy])
    #expect(s.exitKidMode(gate: open))
    #expect(s.selectedIds == [theo])
  }

  @Test func leavingWhenKidModeIsOffRefusesAndChangesNothing() {
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: family())
    s.toggle(theo)
    #expect(!s.exitKidMode(gate: open))
    #expect(!s.canExitKidMode(gate: open))
    #expect(s.selectedIds == [theo])
  }

  @Test func canEnterAndCanExitAskWithoutChangingAnything() {
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: family())
    #expect(s.canEnterKidMode(profileId: ivy, gate: open))
    #expect(!s.canEnterKidMode(profileId: ivy, gate: GrownUpGate()))
    #expect(!s.canEnterKidMode(profileId: "nobody", gate: open))
    #expect(!s.kidMode.isOn)
    #expect(s.enterKidMode(profileId: ivy, gate: open))
    #expect(s.canExitKidMode(gate: open))
    #expect(!s.canExitKidMode(gate: GrownUpGate()))
    #expect(s.kidMode.isOn)
  }

  // MARK: Acceptance: the child's place is saved to their profile and queued for sync

  @Test func aStoryPlayedInKidModeSavesTheKidsPlaceAndQueuesItForSync() async throws {
    let h = try await Harness()
    let s = ListenerSelection(defaults: defaults())
    s.reconcile(with: [profile(a, 0), profile(b, 1)])
    s.toggle(a)
    #expect(s.enterKidMode(profileId: b, gate: open))
    await h.engine.play(
      episodeId: "legends-s1-e01", listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(12))
    await h.engine.pause()
    #expect(try await h.saved(b, "legends-s1-e01") == 12)
    #expect(try await h.saved(a, "legends-s1-e01") == nil)
    let progress = try await h.outbox.pending(limit: .max).compactMap { entry -> String? in
      if case .progress(let p) = entry.op { p.profileId } else { nil }
    }
    #expect(!progress.isEmpty)
    #expect(Set(progress) == [b])
  }
}

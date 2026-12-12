import Foundation
import MWPCore
import Testing

@testable import MWPKit

/// Entering and leaving kid mode against a real engine: a story that is playing carries on, and
/// one that is paused is saved and unloaded first, so it is never re-attributed to the profile on
/// the other side of the change (the child's place written into a grown-up's profile or the
/// other way round).
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct KidModeFlowTests {
  private let story = "legends-s1-e01"

  private var open: GrownUpGate {
    var gate = GrownUpGate()
    gate.unlock()
    return gate
  }

  private func profile(_ id: String, _ order: Int) -> Profile {
    Profile(
      id: id, name: id, avatar: Avatar(symbol: "🐰", colorHex: "#F6D6E1"), sortOrder: order,
      updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d", deleted: false)
  }

  /// `a` listens (the grown-ups' selection); `b` is the child.
  private func selection() -> ListenerSelection {
    let s = ListenerSelection(
      defaults: UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!)
    s.reconcile(with: [profile(a, 0), profile(b, 1)])
    s.toggle(a)
    return s
  }

  /// What `AppContainer.listenersChanged` does with the selection.
  private func settle(_ s: ListenerSelection, _ h: Harness, hold: Bool) async {
    switch ListenerSync.action(
      selected: s.selectedIds, engineListeners: h.engine.listeners, liveProfileIds: [a, b],
      profilesLoaded: true, storyLoaded: h.engine.current != nil, holdListeners: hold)
    {
    case .none: break
    case .change(let ids): await h.engine.changeListeners(ids)
    case .askWhoIsListening(let stop): if stop { await h.engine.stop() }
    }
  }

  /// The sync ops (state, place, listens) queued for `profile`.
  private func ops(_ h: Harness, _ profile: String) async throws -> Int {
    try await h.outbox.pending(limit: .max).filter {
      switch $0.op {
      case .progress(let p): p.profileId == profile
      case .state(let st): st.profileId == profile
      case .listen(let l): l.profileId == profile
      default: false
      }
    }.count
  }

  // MARK: Paused

  @Test func enteringWithAPausedStoryKeepsItsPlaceWithTheGrownUpsAndGivesTheChildNothing()
    async throws
  {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(20))
    await h.engine.pause()
    #expect(try await h.saved(a, story) == 20)

    let outcome = try #require(
      await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine))
    #expect(outcome.heldStoryId == nil)
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))

    #expect(h.engine.current == nil)  // unloaded: the child's own Continue shows
    #expect(h.engine.listeners == [b])
    #expect(try await h.saved(a, story) == 20)
    #expect(try await h.saved(b, story) == nil)
    #expect(try await ops(h, b) == 0)
  }

  @Test func leavingWithAPausedStoryKeepsItsPlaceWithTheChildAndGivesTheGrownUpsNothing()
    async throws
  {
    let h = try await Harness()
    let s = selection()
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(12))
    await h.engine.pause()
    let before = try await ops(h, a)

    let outcome = try #require(await KidModeFlow.leave(gate: open, selection: s, engine: h.engine))
    #expect(outcome.heldStoryId == nil)
    #expect(s.selectedIds == [a])
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))

    #expect(h.engine.current == nil)
    #expect(h.engine.listeners == [a])
    #expect(try await h.saved(b, story) == 12)
    #expect(try await h.saved(a, story) == nil)
    #expect(try await ops(h, a) == before)
    #expect(try await ops(h, a) == 0)
  }

  // MARK: Playing

  @Test func enteringWithAPlayingStoryCarriesOnWithTheChildAsItsListener() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(20))
    let plays = h.player.playCount

    let outcome = try #require(
      await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine))
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))

    #expect(h.engine.isPlaying)
    #expect(h.engine.current?.id == story)
    #expect(h.player.playCount == plays)  // not restarted
    #expect(h.engine.listeners == [b])
    #expect(try await h.saved(a, story) == 20)  // the grown-up's listening ended here
    #expect(try await h.saved(b, story) == 20)  // the child's begins here
  }

  @Test func leavingWithAPlayingStoryCarriesOnWithTheChildWhateverTheGrownUpsChose() async throws {
    let h = try await Harness()
    let s = selection()
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(12))
    let before = try await ops(h, a)
    let plays = h.player.playCount

    let outcome = try #require(await KidModeFlow.leave(gate: open, selection: s, engine: h.engine))
    #expect(outcome.heldStoryId == story)
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))

    #expect(s.selectedIds == [a])
    #expect(h.engine.isPlaying)
    #expect(h.player.playCount == plays)
    #expect(h.engine.listeners == [b])
    #expect(try await h.saved(a, story) == nil)
    #expect(try await ops(h, a) == before)

    // Once the hold is let go (a chooser closed, a story chosen), the grown-ups' selection applies.
    await settle(s, h, hold: false)
    #expect(h.engine.listeners == [a])
  }

  @Test func leavingWithAPlayingStoryAndNobodyChosenDoesNotStopOrAsk() async throws {
    let h = try await Harness()
    let s = ListenerSelection(defaults: UserDefaults(suiteName: "mwp.test.\(UUID().uuidString)")!)
    s.reconcile(with: [profile(a, 0), profile(b, 1)])
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    let outcome = try #require(await KidModeFlow.leave(gate: open, selection: s, engine: h.engine))
    #expect(s.selectedIds.isEmpty)
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))
    #expect(h.engine.isPlaying)
    #expect(h.engine.listeners == [b])
  }

  // MARK: Refused

  @Test func aLockedGateChangesNothingAndStopsNothing() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.engine.pause()
    #expect(
      await KidModeFlow.enter(profileId: b, gate: GrownUpGate(), selection: s, engine: h.engine)
        == nil)
    #expect(h.engine.current?.id == story)  // not unloaded
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.engine.pause()
    #expect(
      await KidModeFlow.leave(gate: GrownUpGate(), selection: s, engine: h.engine) == nil)
    #expect(h.engine.current?.id == story)
    #expect(s.kidMode.isOn)
  }

  // MARK: The hold covers only the story that was playing

  /// Leaves with the child's story playing and the grown-ups' `a` chosen; the hold is on.
  private func heldExit(_ h: Harness, _ s: ListenerSelection) async throws -> KidModeFlow.Outcome {
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(12))
    let outcome = try #require(await KidModeFlow.leave(gate: open, selection: s, engine: h.engine))
    await settle(s, h, hold: outcome.holds(loadedStory: h.engine.current?.id))
    #expect(h.engine.listeners == [b])
    return outcome
  }

  @Test func theHoldEndsWhenTheStoryAdvancesByItself() async throws {
    let h = try await Harness()
    let s = selection()
    let outcome = try await heldExit(h, s)
    await h.send(.ended)  // the story played to its end: the next one starts
    let next = try #require(h.engine.current?.id)
    #expect(next != story)
    #expect(!outcome.holds(loadedStory: next))
    await settle(s, h, hold: outcome.holds(loadedStory: next))
    #expect(h.engine.listeners == [a])
    #expect(h.engine.isPlaying)
    #expect(try await h.saved(a, story) == nil)  // never heard the child's story
  }

  @Test func theHoldEndsWhenNextIsPressed() async throws {
    let h = try await Harness()
    let s = selection()
    let outcome = try await heldExit(h, s)
    await h.engine.next()
    let next = try #require(h.engine.current?.id)
    #expect(next != story)
    await settle(s, h, hold: outcome.holds(loadedStory: next))
    #expect(h.engine.listeners == [a])
    #expect(try await h.saved(a, story) == nil)
    #expect(try await h.saved(b, story) != nil)
  }

  @Test func theHoldEndsWhenNothingIsLoadedAnyMoreAndOnlyThatStoryIsHeld() async throws {
    let h = try await Harness()
    let s = selection()
    let outcome = try await heldExit(h, s)
    #expect(outcome.holds(loadedStory: story))
    #expect(!outcome.holds(loadedStory: nil))
    #expect(!outcome.holds(loadedStory: "legends-s1-e02"))
    #expect(!KidModeFlow.Outcome(heldStoryId: nil).holds(loadedStory: nil))
  }

  // MARK: The sleep timer

  @Test func aPausedStoryPutAwayOnEnterTurnsTheGrownUpsSleepTimerOff() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.engine.pause()
    h.engine.sleepTimer.set(.stories(2))
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func aPausedStoryPutAwayOnLeaveTurnsTheChildsSleepTimerOff() async throws {
    let h = try await Harness()
    let s = selection()
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.engine.pause()
    h.engine.sleepTimer.set(.minutes(15))
    _ = await KidModeFlow.leave(gate: open, selection: s, engine: h.engine)
    #expect(h.engine.sleepTimer.mode == .off)
  }

  @Test func aPlayingStoryKeepsItsSleepTimerThroughEnterAndLeave() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    h.engine.sleepTimer.set(.stories(2))
    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    #expect(h.engine.sleepTimer.mode == .stories(2))
    _ = await KidModeFlow.leave(gate: open, selection: s, engine: h.engine)
    #expect(h.engine.sleepTimer.mode == .stories(2))
  }

  @Test func aRefusedEnterLeavesTheSleepTimerAlone() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.engine.pause()
    h.engine.sleepTimer.set(.stories(2))
    #expect(
      await KidModeFlow.enter(profileId: b, gate: GrownUpGate(), selection: s, engine: h.engine)
        == nil)
    #expect(h.engine.sleepTimer.mode == .stories(2))
  }

  // MARK: Put away as it is

  /// Paused past 90% (900 s story, 855 s): putting it away keeps the place, where unloading as a
  /// finished story would reset it to 0:00 and count another listen.
  @Test func aStoryPausedPastNinetyPercentKeepsItsPlaceWhenPutAway() async throws {
    let h = try await Harness()
    let s = selection()
    await h.engine.play(episodeId: story, listeners: s.selectedIds, reason: .userSelected)
    await h.send(.time(855))
    await h.engine.pause()
    #expect(try await h.saved(a, story) == 855)
    let listens = try await h.listens(a, story)

    _ = await KidModeFlow.enter(profileId: b, gate: open, selection: s, engine: h.engine)
    #expect(h.engine.current == nil)
    #expect(try await h.saved(a, story) == 855)
    #expect(try await h.listens(a, story) == listens)
  }
}

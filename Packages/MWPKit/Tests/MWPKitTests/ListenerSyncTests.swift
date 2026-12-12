import Testing

@testable import MWPKit

@Suite struct ListenerSyncTests {
  private let live: Set<String> = ["a", "b", "c"]

  @Test func nothingBeforeProfilesLoad() {
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["a"], liveProfileIds: [], profilesLoaded: false,
        storyLoaded: true) == .none)
  }

  @Test func sameSetDoesNothing() {
    #expect(
      ListenerSync.action(
        selected: ["a", "b"], engineListeners: ["a", "b"], liveProfileIds: live,
        profilesLoaded: true, storyLoaded: true) == .none)
  }

  /// Kid mode: the selection is the one child and the engine already plays as them.
  @Test func kidModeSelectionMatchingTheEngineDoesNothing() {
    #expect(
      ListenerSync.action(
        selected: ["a"], engineListeners: ["a"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true) == .none)
  }

  @Test func changedSetFollowsSelection() {
    #expect(
      ListenerSync.action(
        selected: ["b"], engineListeners: ["a", "b"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true) == .change(["b"]))
  }

  @Test func deletedProfileIsDroppedFromTheEngineWhenOthersRemain() {
    #expect(
      ListenerSync.action(
        selected: ["a", "gone"], engineListeners: ["a", "gone"], liveProfileIds: live,
        profilesLoaded: true, storyLoaded: true) == .change(["a"]))
  }

  @Test func emptySelectionStopsAStoryAndAsks() {
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["gone"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true) == .askWhoIsListening(stopPlayback: true))
    #expect(
      ListenerSync.action(
        selected: ["gone"], engineListeners: [], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: false) == .askWhoIsListening(stopPlayback: false))
  }

  @Test func noProfilesLeftStillStops() {
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["a"], liveProfileIds: [], profilesLoaded: true,
        storyLoaded: true) == .askWhoIsListening(stopPlayback: true))
  }
}

@Suite struct ListenerChoosingTests {
  private let live: Set<String> = ["a", "b", "c"]

  @Test func phoneClosingDoesntEndTheCarsChoosing() {
    var choosing = ListenerChoosing()
    #expect(!choosing.isChoosing)
    choosing.begin(.carPlay)
    choosing.begin(.phone)
    #expect(choosing.end(.phone) == false)  // the car is still choosing: don't apply
    #expect(choosing.isChoosing)
    #expect(choosing.end(.carPlay) == true)  // last one out applies
    #expect(!choosing.isChoosing)
  }

  @Test func endingWhatNeverBeganAppliesNothing() {
    var choosing = ListenerChoosing()
    #expect(choosing.end(.carPlay) == false)
    choosing.begin(.carPlay)
    choosing.begin(.carPlay)
    #expect(choosing.end(.carPlay) == true)
  }

  @Test func emptySelectionWhileChoosingNeverStops() {
    // Choosing ended with nobody selected while the story played: the engine keeps its
    // listeners (the hold), no stop and no "Who's listening?".
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["a"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true, holdEmptySelection: true) == .none)
    // A non-empty selection still applies under the hold.
    #expect(
      ListenerSync.action(
        selected: ["b"], engineListeners: ["a"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true, holdEmptySelection: true) == .change(["b"]))
  }

  @Test func holdNeverKeepsRecordingForDeletedProfiles() {
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["a", "gone"], liveProfileIds: live,
        profilesLoaded: true, storyLoaded: true, holdEmptySelection: true)
        == .askWhoIsListening(stopPlayback: true))
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: [], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: false, holdEmptySelection: true) == .askWhoIsListening(stopPlayback: false))
  }

  @Test func holdOnlyWhenChoosingEndsWhilePlaying() {
    #expect(ListenerChoosing.holdsEmptySelection(choosingEnded: true, isPlaying: true))
    #expect(!ListenerChoosing.holdsEmptySelection(choosingEnded: true, isPlaying: false))
    #expect(!ListenerChoosing.holdsEmptySelection(choosingEnded: false, isPlaying: true))
  }
}

/// `listenersChanged` also runs mid-choice (a sync brings remote changes, a profile edit).
@Suite struct ListenerSyncWhileChoosingTests {
  private let live: Set<String> = ["a", "b", "c"]

  @Test func remoteChangeMidChoiceWithEmptySelectionDoesntStop() {
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["a"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true, choosing: true) == .none)
    // Nothing loaded: no "Who's listening?" either while a chooser is open.
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: [], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: false, choosing: true) == .none)
  }

  @Test func partialPickIsntAppliedMidChoice() {
    #expect(
      ListenerSync.action(
        selected: ["b"], engineListeners: ["a"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true, choosing: true) == .none)
  }

  @Test func deletedListenerMidChoiceStillStopsRecordingForThem() {
    #expect(
      ListenerSync.action(
        selected: ["b"], engineListeners: ["a", "gone"], liveProfileIds: live,
        profilesLoaded: true, storyLoaded: true, choosing: true) == .change(["a"]))
    #expect(
      ListenerSync.action(
        selected: [], engineListeners: ["gone"], liveProfileIds: live, profilesLoaded: true,
        storyLoaded: true, choosing: true) == .askWhoIsListening(stopPlayback: true))
  }
}

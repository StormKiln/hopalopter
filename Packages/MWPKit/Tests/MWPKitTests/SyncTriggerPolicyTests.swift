import Foundation
import Testing

@testable import MWPKit

@Suite struct SyncTriggerPolicyTests {
  typealias P = SyncTriggerPolicy.Playback
  let t0 = Date(timeIntervalSince1970: 1_000_000)

  @Test func firstPlaybackObservationIsABaseline() {
    var p = SyncTriggerPolicy()
    #expect(p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0) == nil)
  }

  @Test func pauseAndStopAreSavePoints() {
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.playbackChanged(P(storyId: "a", isPlaying: false), now: t0) == .savePoint)
    // Resuming is not a save point.
    #expect(p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0) == nil)
    // Stop (story unloaded) is.
    #expect(p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0) == .savePoint)
    // Nothing changed: nothing to do.
    #expect(p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0) == nil)
  }

  @Test func storyChangeIsASavePoint() {
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.playbackChanged(P(storyId: "b", isPlaying: true), now: t0) == .savePoint)
    // So is a story starting from nothing: other devices learn the new Continue story (#116).
    var q = SyncTriggerPolicy()
    _ = q.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    #expect(q.playbackChanged(P(storyId: "a", isPlaying: true), now: t0) == .savePoint)
    // But not the story the app finds already loaded at launch (the first observation).
    var r = SyncTriggerPolicy()
    #expect(r.playbackChanged(P(storyId: "a", isPlaying: true), now: t0) == nil)
  }

  /// Battery: while a story plays, a sync (a request over the network, which wakes the radio)
  /// goes every 5 minutes, not every 30 s. Pause, stop and story changes still sync at once.
  @Test func syncsEvery5MinutesWhilePlaying() {
    #expect(SyncTriggerPolicy.playingInterval == 300)
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.tick(now: t0.addingTimeInterval(30), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(299.9), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(300), isPlaying: true) == .playing)
    // Coalesced: the next is 5 minutes after the last one, however often we tick.
    #expect(p.tick(now: t0.addingTimeInterval(301), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(599), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(600), isPlaying: true) == .playing)
  }

  /// The ticker sleeps until the next playing sync is due instead of waking every few seconds.
  @Test func saysWhenTheNextPlayingSyncIsDue() {
    var p = SyncTriggerPolicy()
    #expect(p.nextPlayingSync == nil)  // nothing playing seen yet
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.nextPlayingSync == t0.addingTimeInterval(300))
    // A save point restarts the cadence, and moves the due time.
    _ = p.playbackChanged(P(storyId: "b", isPlaying: true), now: t0.addingTimeInterval(100))
    #expect(p.nextPlayingSync == t0.addingTimeInterval(400))
    #expect(p.tick(now: t0.addingTimeInterval(400), isPlaying: true) == .playing)
    #expect(p.nextPlayingSync == t0.addingTimeInterval(700))
  }

  /// How long the ticker sleeps: until the next playing sync, or a whole interval when that is
  /// already past (offline, where `tick` holds the sync back), never a busy loop.
  @Test func theTickerSleepsUntilTheNextPlayingSync() {
    var p = SyncTriggerPolicy()
    #expect(p.secondsUntilNextTick(now: t0) == 300)  // nothing seen yet: a whole interval
    _ = p.pathChanged(satisfied: true)
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.secondsUntilNextTick(now: t0.addingTimeInterval(100)) == 200)
    _ = p.pathChanged(satisfied: false)
    #expect(p.tick(now: t0.addingTimeInterval(300), isPlaying: true) == nil)
    #expect(p.secondsUntilNextTick(now: t0.addingTimeInterval(300)) == 300)
  }

  /// The wall clock went back (set by hand, a time zone fix): the ticker never sleeps longer
  /// than one interval, and the cadence starts again from the new time.
  @Test func aClockThatGoesBackNeitherStallsNorSpinsTheTicker() {
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    let earlier = t0.addingTimeInterval(-3 * 3600)
    #expect(p.secondsUntilNextTick(now: earlier) == 300)
    #expect(p.tick(now: earlier, isPlaying: true) == .playing)
    #expect(p.nextPlayingSync == earlier.addingTimeInterval(300))
  }

  /// Offline, a playing sync would only fail (and retry); the network coming back syncs anyway.
  @Test func noPlayingSyncWhileOffline() {
    var p = SyncTriggerPolicy()
    _ = p.pathChanged(satisfied: true)
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    _ = p.pathChanged(satisfied: false)
    #expect(p.tick(now: t0.addingTimeInterval(300), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(900), isPlaying: true) == nil)
    #expect(p.pathChanged(satisfied: true, now: t0.addingTimeInterval(900)) == .networkRegained)
    // The regained sync restarted the cadence.
    #expect(p.tick(now: t0.addingTimeInterval(901), isPlaying: true) == nil)
  }

  @Test func neverWhileNotPlaying() {
    var p = SyncTriggerPolicy()
    #expect(p.tick(now: t0, isPlaying: false) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(300), isPlaying: false) == nil)
  }

  @Test func aSavePointRestartsTheCadence() {
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    _ = p.playbackChanged(P(storyId: "b", isPlaying: true), now: t0.addingTimeInterval(20))
    #expect(p.tick(now: t0.addingTimeInterval(300), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(320), isPlaying: true) == .playing)
  }

  @Test func networkRegainedOnlyOnTransition() {
    var p = SyncTriggerPolicy()
    #expect(p.pathChanged(satisfied: true) == nil)  // baseline (launch already syncs)
    #expect(p.pathChanged(satisfied: true) == nil)
    #expect(p.pathChanged(satisfied: false) == nil)
    #expect(p.pathChanged(satisfied: false) == nil)
    #expect(p.pathChanged(satisfied: true) == .networkRegained)
    var q = SyncTriggerPolicy()
    #expect(q.pathChanged(satisfied: false) == nil)
    #expect(q.pathChanged(satisfied: true) == .networkRegained)
  }
}

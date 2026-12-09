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
    // Loading the first story from nothing is not.
    var q = SyncTriggerPolicy()
    _ = q.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    #expect(q.playbackChanged(P(storyId: "a", isPlaying: true), now: t0) == nil)
  }

  @Test func syncsEvery30SecondsWhilePlaying() {
    var p = SyncTriggerPolicy()
    _ = p.playbackChanged(P(storyId: nil, isPlaying: false), now: t0)
    _ = p.playbackChanged(P(storyId: "a", isPlaying: true), now: t0)
    #expect(p.tick(now: t0.addingTimeInterval(10), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(29.9), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(30), isPlaying: true) == .playing)
    // Coalesced: the next is 30 s after the last one, however often we tick.
    #expect(p.tick(now: t0.addingTimeInterval(31), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(59), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(60), isPlaying: true) == .playing)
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
    #expect(p.tick(now: t0.addingTimeInterval(35), isPlaying: true) == nil)
    #expect(p.tick(now: t0.addingTimeInterval(50), isPlaying: true) == .playing)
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

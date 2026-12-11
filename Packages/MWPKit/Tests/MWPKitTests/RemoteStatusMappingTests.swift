import Foundation
import Testing

@testable import MWPKit

@Suite struct RemoteStatusMappingTests {
  func map(
    _ state: ReceiverPlayerState, _ reason: ReceiverIdleReason = .none, position: Double = 5,
    continues: Bool = false
  ) -> RemoteStatus? {
    RemoteStatusMapping.status(
      state: state, idleReason: reason, position: position, queueContinues: continues)
  }

  @Test func activeStatesMapWithTheirPosition() {
    #expect(map(.playing, position: 7) == .playing(7))
    #expect(map(.paused, position: 8) == .paused(8))
    #expect(map(.buffering) == .buffering)
    #expect(map(.loading) == .buffering)
    #expect(map(.unknown) == nil)
  }

  @Test func finishedIsTheEndOnlyWhenTheQueueDoesNotGoOn() {
    #expect(map(.idle, .finished, continues: false) == .ended)
    #expect(map(.idle, .finished, continues: true) == .itemFinished)
  }

  @Test func errorFailsAndOtherIdleReasonsAreNotAnEnd() {
    #expect(map(.idle, .error) == .failed("The speaker stopped playing this story."))
    #expect(map(.idle, .error, continues: true) != nil)
    #expect(map(.idle, .cancelled) == nil)
    #expect(map(.idle, .interrupted) == nil)
    #expect(map(.idle, .none) == nil)
  }
}

@Suite struct RemoteItemTests {
  let url = URL(string: "https://cdn.example.com/s/e1.m4a?k=secret")!

  @Test func customDataRoundTrips() {
    let data = RemoteItem.customData(episodeId: "e1", nonce: "n1")
    let item = RemoteItem(customData: data, itemId: 4, url: url)
    #expect(item == RemoteItem(episodeId: "e1", itemId: 4, url: url, nonce: "n1"))
  }

  @Test func missingOrForeignCustomDataGivesNoEpisode() {
    #expect(RemoteItem(customData: nil, itemId: nil, url: nil).episodeId == nil)
    #expect(RemoteItem(customData: "text", itemId: 1, url: nil).episodeId == nil)
    #expect(RemoteItem(customData: ["episodeId": 5], itemId: 1, url: nil).episodeId == nil)
    let noEpisode = RemoteItem.customData(episodeId: nil, nonce: "n")
    #expect(RemoteItem(customData: noEpisode, itemId: 1, url: nil).nonce == "n")
  }

  /// An aborted load of ours. The app never cancels a load, so a cancelled one was dropped by
  /// the SDK: while the session is suspended or ending (the connection went) that is no failure
  /// (the story isn't over; a resume adopts what the speaker has, or reloads, and an end brings
  /// it back here); otherwise the load is lost and the story can't play there.
  @Test func aCancelledLoadFailsOnlyWhileTheSessionIsUp() {
    #expect(RemoteStatusMapping.loadAborted(.replaced, sessionInterrupted: false) == nil)
    #expect(RemoteStatusMapping.loadAborted(.replaced, sessionInterrupted: true) == nil)
    #expect(RemoteStatusMapping.loadAborted(.cancelled, sessionInterrupted: true) == nil)
    #expect(
      RemoteStatusMapping.loadAborted(.cancelled, sessionInterrupted: false)
        == .failed("The speaker couldn't play this story."))
  }
}

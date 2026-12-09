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
}

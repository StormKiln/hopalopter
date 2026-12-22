import Foundation
import MWPCore
import Testing

@Suite struct PlaybackRulesTests {
  private func start(_ reason: StartReason, _ saved: [Double?], duration: Double = 900) -> Double {
    PlaybackRules.startPosition(reason: reason, savedPositions: saved, duration: duration)
  }

  @Test func sequentialAlwaysZero() {
    #expect(start(.sequentialAdvance, [300]) == 0)
  }
  @Test func selectedResumesEarliest() {
    #expect(start(.userSelected, [300, 120]) == 120)
  }
  @Test func listenerWithNoProgressPullsToZero() {
    #expect(start(.userSelected, [300, nil]) == 0)
  }
  @Test func nearEndRestarts() {
    #expect(start(.userSelected, [897]) == 0)
  }
  @Test func startOverZero() {
    #expect(start(.startOver, [300]) == 0)
  }
  @Test func emptyPositionsIsZero() {
    #expect(start(.userSelected, []) == 0)
  }
  @Test func unknownDurationReturnsEarliestClampedNonNegative() {
    #expect(start(.userSelected, [300, 120], duration: 0) == 120)
    #expect(start(.userSelected, [-5], duration: -1) == 0)
  }

  @Test func aStoryIsFinishedOnlyByAListenSinceItWasStarted() {
    let start = Date(timeIntervalSince1970: 100)
    func finished(_ position: Double, _ listen: Date?) -> Bool {
      PlaybackRules.isFinished(position: position, lastListen: listen, startedAt: start)
    }
    #expect(finished(0, start + 60))
    #expect(finished(0, start))
    #expect(!finished(0, start - 60))  // heard before, started again
    #expect(!finished(0, nil))
    #expect(!finished(12, start + 60))  // past 90%, not yet at the end
  }
}

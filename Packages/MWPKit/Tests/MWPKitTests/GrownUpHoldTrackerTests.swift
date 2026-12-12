import CoreGraphics
import Testing

@testable import MWPKit

/// The multi-finger hold's decisions, with fingers landing at any moment. (The UIKit recognizer
/// only forwards touches here; `SmokeTests` drives the real thing with fingers landing together.)
@Suite struct GrownUpHoldTrackerTests {
  let origin = CGPoint(x: 100, y: 100)

  func tracker(fingers: Int = 2) -> GrownUpHoldTracker {
    GrownUpHoldTracker(gesture: GrownUpHoldGesture(fingers: fingers, duration: 2))
  }

  @Test func twoFingersLandingTogetherAndHeldForTheDurationComplete() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    #expect(t.touchDown(id: 2, at: origin, time: 10) == .pressing(since: 10))
    #expect(t.tick(time: 11.9) == .pressing(since: 10))
    #expect(t.tick(time: 12) == .completed)
  }

  @Test(arguments: [0.08, 0.3, 0.5, 1.5])
  func fingersLandingApartCompleteTwoSecondsAfterTheSecondLands(gap: Double) {
    var t = tracker()
    #expect(t.touchDown(id: 1, at: origin, time: 10) == .waiting)
    #expect(t.tick(time: 10 + gap) == .waiting)
    #expect(t.touchDown(id: 2, at: origin, time: 10 + gap) == .pressing(since: 10 + gap))
    // Two seconds from the FIRST landing is not enough.
    #expect(t.tick(time: 12 + gap - 0.01) == .pressing(since: 10 + gap))
    #expect(t.tick(time: 12 + gap) == .completed)
  }

  @Test func oneFingerNeverPresses() {
    var t = tracker()
    #expect(t.touchDown(id: 1, at: origin, time: 10) == .waiting)
    for second in stride(from: 10.5, through: 13, by: 0.5) {
      #expect(t.tick(time: second) == .waiting)
    }
    #expect(t.touchMoved(id: 1, to: origin, time: 11) == .waiting)
  }

  @Test func oneFingerGestureTakesOneFinger() {
    var t = tracker(fingers: 1)
    #expect(t.touchDown(id: 1, at: origin, time: 10) == .pressing(since: 10))
    #expect(t.tick(time: 12) == .completed)
  }

  @Test func aLiftAfterOneSecondFailsAndNothingCompletesAfterwards() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    #expect(t.touchUp(id: 2, time: 11) == .failed)
    #expect(t.tick(time: 12) == .failed)
    #expect(t.tick(time: 20) == .failed)
    // A finger landing again does not bring it back.
    #expect(t.touchDown(id: 3, at: origin, time: 12) == .failed)
  }

  @Test func oneFingerLiftingWhileTheOtherHoldsFails() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    #expect(t.touchUp(id: 1, time: 11) == .failed)
    #expect(t.tick(time: 12.6) == .failed)
  }

  @Test func aLiftBeforeTheSecondFingerLandsFails() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    #expect(t.touchUp(id: 1, time: 10.2) == .failed)
    #expect(t.touchDown(id: 2, at: origin, time: 10.3) == .failed)
  }

  @Test func aThirdFingerBeforeTheHoldFails() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    #expect(t.touchDown(id: 2, at: origin, time: 10.1) == .pressing(since: 10.1))
    #expect(t.touchDown(id: 3, at: origin, time: 10.2) == .failed)
    #expect(t.tick(time: 13) == .failed)
  }

  @Test func aThirdFingerDuringTheHoldFails() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    #expect(t.touchDown(id: 3, at: origin, time: 11.5) == .failed)
    #expect(t.tick(time: 12) == .failed)
  }

  @Test func threeFingersLandingTogetherFail() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    #expect(t.touchDown(id: 3, at: origin, time: 10) == .failed)
  }

  @Test func driftingPastTheAllowableMovementFails() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    let past = CGPoint(x: origin.x + 20.5, y: origin.y)
    #expect(t.touchMoved(id: 2, to: past, time: 11) == .failed)
    #expect(t.tick(time: 12) == .failed)
  }

  @Test func driftingJustUnderTheAllowableMovementStillCompletes() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    // Along a diagonal: 14 x 14 is 19.8 pt from where it landed, under 20.
    #expect(
      t.touchMoved(id: 1, to: CGPoint(x: origin.x + 14, y: origin.y + 14), time: 11)
        == .pressing(since: 10))
    #expect(t.tick(time: 12) == .completed)
  }

  @Test func driftIsFromWhereEachFingerLanded() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: CGPoint(x: 500, y: 500), time: 10)
    #expect(
      t.touchMoved(id: 2, to: CGPoint(x: 510, y: 510), time: 11) == .pressing(since: 10))
    #expect(t.touchMoved(id: 2, to: CGPoint(x: 100, y: 100), time: 11.5) == .failed)
  }

  @Test func aMoveOfAnUnknownFingerIsIgnored() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    #expect(t.touchMoved(id: 9, to: CGPoint(x: 900, y: 900), time: 10.5) == .waiting)
  }

  @Test func cancelFailsWhetherWaitingOrPressing() {
    var waiting = tracker()
    waiting.touchDown(id: 1, at: origin, time: 10)
    #expect(waiting.cancelled() == .failed)

    var pressing = tracker()
    pressing.touchDown(id: 1, at: origin, time: 10)
    pressing.touchDown(id: 2, at: origin, time: 10)
    #expect(pressing.cancelled() == .failed)
    #expect(pressing.tick(time: 12) == .failed)
  }

  @Test func theClockFiringAfterAFailureDoesNotComplete() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    t.touchDown(id: 3, at: origin, time: 10.5)
    #expect(t.tick(time: 12.0) == .failed)
    #expect(t.tick(time: 12.5) == .failed)
  }

  @Test func aCompletedHoldStaysCompletedWhenTheFingersLift() {
    var t = tracker()
    t.touchDown(id: 1, at: origin, time: 10)
    t.touchDown(id: 2, at: origin, time: 10)
    t.tick(time: 12)
    #expect(t.touchUp(id: 1, time: 12.1) == .completed)
    #expect(t.touchUp(id: 2, time: 12.2) == .completed)
  }
}

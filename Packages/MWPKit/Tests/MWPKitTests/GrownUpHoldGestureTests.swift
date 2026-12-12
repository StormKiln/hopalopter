import Testing

@testable import MWPKit

/// The numbers the hold's recognizers are built from. That they reach the real gesture (two
/// fingers on the kid lock corner, one finger elsewhere) is `SmokeTests`' and the manual check's.
@Suite struct GrownUpHoldGestureTests {
  @Test func oneFingerHoldsForTheGatesDurationAndMayDriftLittle() {
    let gesture = GrownUpGate(holdDuration: 2).holdGesture()
    #expect(gesture.fingers == 1)
    #expect(gesture.minimumDuration == 2)
    #expect(gesture.allowableMovement == 10)
  }

  @Test func twoFingersHoldForTheSameDurationAndMayDriftMore() {
    let gesture = GrownUpGate(holdDuration: 2).holdGesture(fingers: 2)
    #expect(gesture.fingers == 2)
    #expect(gesture.minimumDuration == 2)
    #expect(gesture.allowableMovement == 20)
  }

  @Test func kidModeLeavesWithTwoFingers() {
    #expect(GrownUpHoldGesture.kidModeExitFingers == 2)
  }

  @Test func fewerThanOneFingerIsOne() {
    #expect(GrownUpHoldGesture(fingers: 0, duration: 2).fingers == 1)
  }

  @Test func theHintNamesTheFingersAndTheDuration() {
    #expect(
      GrownUpGate().holdGesture(fingers: 2).spokenHint == "Hold with two fingers for 2 seconds")
    #expect(
      GrownUpGate(holdDuration: 1.5).holdGesture(fingers: 3).spokenHint
        == "Hold with three fingers for 1.5 seconds")
    #expect(GrownUpGate().holdGesture().spokenHint == "Press and hold for 2 seconds")
  }
}

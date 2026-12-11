import Foundation
import Testing

@testable import MWPKit

/// The grown-up check: press and hold for `holdDuration`, unlocked for `unlockWindow`.
@Suite struct GrownUpGateTests {
  let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

  @Test func startsLockedWithTheFamilyDefaults() {
    let gate = GrownUpGate()
    #expect(gate.holdDuration == 2)
    #expect(gate.unlockWindow == 300)
    #expect(!gate.isUnlocked(at: t0))
  }

  @Test func releasedEarlyDoesNotUnlock() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    let unlocked = gate.release(heldFor: 1.99, at: t0)
    #expect(!unlocked)
    #expect(!gate.isUnlocked(at: t0))
    #expect(gate.unlockedUntil == nil)
  }

  @Test func heldTheFullTimeUnlocks() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    let unlocked = gate.release(heldFor: 2, at: t0)
    #expect(unlocked)
    #expect(gate.isUnlocked(at: t0))
    #expect(gate.unlockedUntil == t0.addingTimeInterval(300))
  }

  @Test func unlockExpiresAfterTheWindow() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    gate.unlock(at: t0)
    #expect(gate.isUnlocked(at: t0.addingTimeInterval(299.9)))
    #expect(!gate.isUnlocked(at: t0.addingTimeInterval(300)))
    #expect(!gate.isUnlocked(at: t0.addingTimeInterval(301)))
  }

  @Test func explicitLockEndsTheUnlock() {
    var gate = GrownUpGate()
    gate.unlock(at: t0)
    gate.lock()
    #expect(!gate.isUnlocked(at: t0))
    #expect(gate.unlockedUntil == nil)
  }

  @Test func durationsAreParameters() {
    var gate = GrownUpGate(holdDuration: 3, unlockWindow: 30)
    let early = gate.release(heldFor: 2.9, at: t0)
    #expect(!early)
    let full = gate.release(heldFor: 3, at: t0)
    #expect(full)
    #expect(gate.isUnlocked(at: t0.addingTimeInterval(29)))
    #expect(!gate.isUnlocked(at: t0.addingTimeInterval(30)))
  }

  @Test func unlockingAgainRestartsTheWindow() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    gate.unlock(at: t0)
    gate.unlock(at: t0.addingTimeInterval(200))
    #expect(gate.isUnlocked(at: t0.addingTimeInterval(400)))
  }

  @Test func progressIsClampedToZeroAndOne() {
    let gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    #expect(gate.holdProgress(heldFor: -1) == 0)
    #expect(gate.holdProgress(heldFor: 0.5) == 0.25)
    #expect(gate.holdProgress(heldFor: 2) == 1)
    #expect(gate.holdProgress(heldFor: 9) == 1)
  }

  @Test func spokenDurationsMatchTheOriginalCopy() {
    #expect(GrownUpGate.spoken(2) == "2 seconds")
    #expect(GrownUpGate.spoken(1) == "1 second")
    #expect(GrownUpGate.spoken(300) == "5 minutes")
    #expect(GrownUpGate.spoken(60) == "1 minute")
    #expect(GrownUpGate.spoken(90) == "90 seconds")
  }
}

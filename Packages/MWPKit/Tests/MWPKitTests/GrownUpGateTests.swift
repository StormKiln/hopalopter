import Foundation
import Testing

@testable import MWPKit

/// The grown-up check: press and hold for `holdDuration`, unlocked for `unlockWindow`. That a
/// press released early does not unlock is the gesture's own rule, covered by
/// `SmokeTests.testGrownUpHoldUnlocksFamilyAndLockLocksAgain`.
@Suite struct GrownUpGateTests {
  let t0 = ContinuousClock.Instant.now

  func later(_ seconds: Double) -> ContinuousClock.Instant { t0.advanced(by: .seconds(seconds)) }

  @Test func startsLockedWithTheFamilyDefaults() {
    let gate = GrownUpGate()
    #expect(gate.holdDuration == 2)
    #expect(gate.unlockWindow == 300)
    #expect(!gate.isUnlocked(at: t0))
    #expect(!gate.expires(at: t0))
  }

  @Test func unlockingOpensForTheWindow() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    gate.unlock(at: t0)
    #expect(gate.isUnlocked(at: t0))
    #expect(gate.expires(at: t0))
  }

  @Test func unlockExpiresAfterTheWindow() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    gate.unlock(at: t0)
    #expect(gate.isUnlocked(at: later(299.9)))
    #expect(!gate.isUnlocked(at: later(300)))
    #expect(!gate.isUnlocked(at: later(301)))
    #expect(!gate.expires(at: later(301)))
  }

  @Test func explicitLockEndsTheUnlock() {
    var gate = GrownUpGate()
    gate.unlock(at: t0)
    gate.lock()
    #expect(!gate.isUnlocked(at: t0))
    #expect(!gate.expires(at: t0))
  }

  @Test func openEndedUnlockStaysUnlockedUntilLocked() {
    var gate = GrownUpGate()
    gate.unlock(until: nil)
    #expect(gate.isUnlocked(at: t0))
    #expect(gate.isUnlocked(at: later(86_400)))
    #expect(!gate.expires(at: t0))
    gate.lock()
    #expect(!gate.isUnlocked(at: later(86_400)))
  }

  @Test func unlockUntilAGivenInstant() {
    var gate = GrownUpGate()
    gate.unlock(until: later(10))
    #expect(gate.isUnlocked(at: later(9)))
    #expect(!gate.isUnlocked(at: later(10)))
  }

  @Test func expiryIsWhenTheUnlockEnds() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    #expect(gate.expiry == nil)
    gate.unlock(at: t0)
    #expect(gate.expiry == later(300))
    gate.unlock(until: later(10))
    #expect(gate.expiry == later(10))
    gate.unlock(until: nil)
    #expect(gate.expiry == nil)  // open-ended: nothing to wait for
    gate.unlock(at: t0)
    gate.lock()
    #expect(gate.expiry == nil)
  }

  @Test func unlockingAgainRestartsTheWindow() {
    var gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    gate.unlock(at: t0)
    gate.unlock(at: later(200))
    #expect(gate.isUnlocked(at: later(400)))
  }

  @Test func gatesAreIndependent() {
    var family = GrownUpGate()
    let bedtime = GrownUpGate(holdDuration: 3, unlockWindow: 30)
    family.unlock(at: t0)
    #expect(family.isUnlocked(at: t0))
    #expect(!bedtime.isUnlocked(at: t0))
  }

  @Test func progressIsClampedToZeroAndOne() {
    let gate = GrownUpGate(holdDuration: 2, unlockWindow: 300)
    #expect(gate.holdProgress(heldFor: -1) == 0)
    #expect(gate.holdProgress(heldFor: 0.5) == 0.25)
    #expect(gate.holdProgress(heldFor: 2) == 1)
    #expect(gate.holdProgress(heldFor: 9) == 1)
  }

  @Test func progressWaitsOutTapsAndScrollStarts() {
    let gate = GrownUpGate()
    #expect(!gate.showsProgress(heldFor: 0.1))
    #expect(!gate.showsProgress(heldFor: 0.29))
    #expect(gate.showsProgress(heldFor: 0.3))
  }

  @Test func spokenDurationsMatchTheOriginalCopy() {
    #expect(GrownUpGate.spoken(2) == "2 seconds")
    #expect(GrownUpGate.spoken(1) == "1 second")
    #expect(GrownUpGate.spoken(300) == "5 minutes")
    #expect(GrownUpGate.spoken(60) == "1 minute")
    #expect(GrownUpGate.spoken(90) == "90 seconds")
  }

  @Test func spokenDurationsKeepAFraction() {
    #expect(GrownUpGate.spoken(1.5) == "1.5 seconds")
    #expect(GrownUpGate.spoken(0.5) == "0.5 seconds")
    #expect(GrownUpGate.spoken(2.04) == "2 seconds")
  }
}

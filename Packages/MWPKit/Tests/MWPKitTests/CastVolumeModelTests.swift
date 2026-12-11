import Foundation
import Testing

@testable import MWPKit

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastVolumeModelTests {
  /// What reached the speaker, and the model's clock and sleep.
  @MainActor final class Sent {
    var volumes: [Float] = []
    var muted: [Bool] = []
    var date = Date(timeIntervalSince1970: 1_000)
    let sleeper = ManualSleeper()

    func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
  }

  func make(
    volume: Float = 0.4, muted: Bool = false, traits: CastVolumeTraits = CastVolumeTraits(),
    connected: Bool = true, foreground: Bool = true
  ) -> (CastVolumeModel, Sent) {
    let sent = Sent()
    let sleeper = sent.sleeper
    let model = CastVolumeModel(
      now: { sent.date }, sleep: { try await sleeper.sleep($0) })
    model.hooks.setVolume = { sent.volumes.append($0) }
    model.hooks.setMuted = { sent.muted.append($0) }
    model.isForeground = foreground
    if connected { model.sessionStarted(volume: volume, muted: muted, traits: traits) }
    return (model, sent)
  }

  // MARK: Mapping

  @Test func mapsTheDeviceRangeToTheSlider() {
    let traits = CastVolumeTraits(minimum: 0.2, maximum: 0.6, increment: 0.04)
    #expect(traits.normalized(0.2) == 0)
    #expect(abs(traits.normalized(0.4) - 0.5) < 0.0001)
    #expect(traits.normalized(0.6) == 1)
    #expect(traits.normalized(0.9) == 1)  // out of range is clamped
    #expect(traits.normalized(0) == 0)
    #expect(abs(traits.device(fromNormalized: 0.5) - 0.4) < 0.0001)
    #expect(traits.device(fromNormalized: 2) == 0.6)
    #expect(abs(traits.normalizedStep - 0.1) < 0.0001)
  }

  @Test func theSDKsDefaultTraitsStepFivePercent() {
    let traits = CastVolumeTraits()
    #expect(!traits.isFixed)
    #expect(traits.normalizedStep == 0.05)
    #expect(traits.device(fromNormalized: 0.25) == 0.25)
  }

  @Test func fixedVolumeDevicesAreDetected() {
    #expect(CastVolumeTraits(increment: 0).isFixed)
    #expect(CastVolumeTraits(minimum: 1, maximum: 1).isFixed)
    #expect(CastVolumeTraits(increment: 0).normalized(0.5) == 0)
    #expect(CastVolumeTraits(increment: 0).normalizedStep == 0)
  }

  // MARK: Availability

  @Test func hardwareButtonsAreWantedOnlyWhileConnectedAdjustableAndInTheForeground() {
    let (m, _) = make(connected: false, foreground: false)
    #expect(!m.isAvailable && !m.wantsHardwareButtons)
    m.sessionStarted(volume: 0.5, muted: false, traits: CastVolumeTraits())
    #expect(m.isAvailable)
    #expect(!m.wantsHardwareButtons)  // not in the foreground
    m.isForeground = true
    #expect(m.wantsHardwareButtons)
    m.isForeground = false
    #expect(!m.wantsHardwareButtons)
    m.isForeground = true
    m.sessionEnded()
    #expect(!m.isAvailable && !m.wantsHardwareButtons)
  }

  @Test func fixedVolumeSpeakersKeepTheButtonsAndShowNoSlider() {
    let (m, _) = make(traits: CastVolumeTraits(increment: 0))
    m.isForeground = true
    #expect(!m.isAvailable && !m.wantsHardwareButtons)
    m.setLevel(0.9)
    m.step(up: true)
    #expect(m.level == 0)
  }

  // MARK: Slider

  @Test func theSliderSendsTheDeviceVolumeAndShowsItAtOnce() {
    let (m, sent) = make(traits: CastVolumeTraits(minimum: 0, maximum: 0.5, increment: 0.05))
    m.setLevel(0.5)
    #expect(m.level == 0.5)
    #expect(sent.volumes == [0.25])
    sent.advance(0.2)
    m.setLevel(3)
    #expect(m.level == 1)
    #expect(sent.volumes.last == 0.5)
    #expect(m.percent == 100)
    #expect(m.accessibilityValue == "100 percent")
  }

  @Test func raisingTheSliderFromMutedUnmutes() {
    let (m, sent) = make(volume: 0.3, muted: true)
    #expect(m.sliderValue == 0 && m.accessibilityValue == "Muted")
    m.setLevel(0.6)
    #expect(!m.isMuted)
    #expect(sent.muted == [false])
    #expect(sent.volumes == [0.6])
    m.toggleMuted()
    #expect(m.isMuted && sent.muted == [false, true])
  }

  @Test func stepsMoveByTheReceiversIncrementWithoutDrifting() {
    let (m, sent) = make(volume: 0)
    for _ in 0..<20 {
      m.step(up: true)
      sent.advance(0.2)
    }
    #expect(m.level == 1)
    #expect(sent.volumes.last == 1)
    for _ in 0..<5 {  // at the top: stays
      m.step(up: true)
      sent.advance(0.2)
    }
    #expect(m.level == 1)
    for _ in 0..<20 {
      m.step(up: false)
      sent.advance(0.2)
    }
    #expect(m.level == 0)
    m.step(up: false)
    #expect(m.level == 0)
  }

  @Test func theMuteToggleNeedsAReceiverThatCanMute() {
    let (m, sent) = make(traits: CastVolumeTraits(supportsMuting: false))
    m.toggleMuted()
    #expect(!m.isMuted && sent.muted.isEmpty)
  }

  // MARK: Following the receiver

  @Test func theSliderFollowsChangesMadeElsewhereWithoutAPopup() {
    let (m, sent) = make(volume: 0.4)
    m.received(volume: 0.45, muted: false)
    #expect(abs(m.level - 0.45) < 0.0001)
    #expect(!m.isPopupVisible)
    #expect(sent.volumes.isEmpty)  // never sent back
    m.received(volume: 0.45, muted: true)  // muted elsewhere
    #expect(m.isMuted && !m.isPopupVisible)
  }

  @Test func aPopupThatIsShowingStaysInSyncWithTheSpeaker() {
    let (m, _) = make(volume: 0.4)
    m.phoneVolumeButtonPressed()
    m.received(volume: 0.7, muted: false)  // changed on the speaker itself
    #expect(abs(m.level - 0.7) < 0.0001 && abs(m.sliderValue - 0.7) < 0.0001)
    m.received(volume: 0.7, muted: true)
    #expect(m.isMuted && m.sliderValue == 0)
    #expect(m.isPopupVisible)  // and it didn't hide or restart anything
  }

  @Test func theEchoOfAnOwnChangeIsNotShownAsAChange() {
    let (m, _) = make(volume: 0.4)
    m.setLevel(0.7)
    m.received(volume: 0.7, muted: false)
    #expect(m.level == 0.7 && !m.isPopupVisible)
    // A later change by someone else moves the slider, still without a popup.
    m.received(volume: 0.6, muted: false)
    #expect(abs(m.level - 0.6) < 0.0001 && !m.isPopupVisible)
  }

  @Test func whatTheReceiverReportsWhileDraggingIsIgnored() {
    let (m, _) = make(volume: 0.4)
    m.setAdjusting(true)
    m.setLevel(0.8)
    m.received(volume: 0.5, muted: false)  // an older step coming back
    #expect(m.level == 0.8)
    m.setAdjusting(false)
    m.received(volume: 0.8, muted: false)
    #expect(m.level == 0.8 && !m.isPopupVisible)
  }

  // MARK: Throttle and stale echoes

  @Test func theSliderSendsAtMostOncePerIntervalAndEndsOnTheLatest() async {
    let (m, sent) = make(volume: 0)
    m.setAdjusting(true)
    m.setLevel(0.1)
    m.setLevel(0.2)
    m.setLevel(0.3)  // 60 a second: all inside the interval
    #expect(sent.volumes == [0.1])
    await eventually { !sent.sleeper.pending.isEmpty }
    #expect(sent.sleeper.pending == [.milliseconds(150)])  // one trailing send, not three
    sent.advance(0.15)
    sent.sleeper.fire(.milliseconds(150))
    await eventually { sent.volumes.count == 2 }
    #expect(sent.volumes == [0.1, 0.3])  // the latest, not each step
    sent.advance(0.5)
    m.setLevel(0.4)  // the interval has passed: at once
    #expect(sent.volumes == [0.1, 0.3, 0.4])
    #expect(sent.sleeper.pending.isEmpty)
  }

  @Test func lettingGoSendsTheFinalValueAtOnce() {
    let (m, sent) = make(volume: 0)
    m.setAdjusting(true)
    m.setLevel(0.1)
    m.setLevel(0.9)
    #expect(sent.volumes == [0.1])
    m.setAdjusting(false)
    #expect(sent.volumes == [0.1, 0.9])
    m.setAdjusting(false)  // nothing left to send
    #expect(sent.volumes.count == 2)
  }

  @Test func lateEchoesAfterReleaseChangeNothingAndNeverFlash() {
    let (m, sent) = make(volume: 0)
    m.setAdjusting(true)
    m.setLevel(0.2)
    sent.advance(0.2)
    m.setLevel(0.5)
    sent.advance(0.2)
    m.setLevel(0.8)
    m.setAdjusting(false)
    #expect(sent.volumes == [0.2, 0.5, 0.8])
    // The speaker reports the earlier steps after the finger has gone.
    sent.advance(0.3)
    m.received(volume: 0.2, muted: false)
    m.received(volume: 0.5, muted: false)
    #expect(m.level == 0.8)
    #expect(!m.isPopupVisible)
    m.received(volume: 0.8, muted: false)  // the echo of the last one ends it
    #expect(m.level == 0.8 && !m.isPopupVisible)
    // Then it is someone else's change again.
    m.received(volume: 0.3, muted: false)
    #expect(abs(m.level - 0.3) < 0.0001 && !m.isPopupVisible)
  }

  @Test func reportsAreEchoesOnlyForASecondAfterTheLastSend() {
    let (m, sent) = make(volume: 0)
    m.setLevel(0.5)
    sent.advance(0.9)
    m.received(volume: 0.2, muted: false)  // stale: ignored
    #expect(m.level == 0.5 && !m.isPopupVisible)
    sent.advance(0.2)  // the echo never came (the speaker rounded it): the window is over
    m.received(volume: 0.45, muted: false)
    #expect(abs(m.level - 0.45) < 0.0001 && !m.isPopupVisible)
  }

  @Test func rapidVoiceOverStepsAreThrottledToo() async {
    let (m, sent) = make(volume: 0.5)
    for _ in 0..<3 { m.step(up: true) }  // no drag: no release to send the last one
    #expect(sent.volumes == [0.55])
    await eventually { !sent.sleeper.pending.isEmpty }
    sent.advance(0.15)
    sent.sleeper.fire(.milliseconds(150))
    await eventually { sent.volumes.count == 2 }
    #expect(sent.volumes.last.map { abs($0 - 0.65) < 0.0001 } == true)
    // Their echoes, in order and late, don't move the slider back or flash.
    m.received(volume: 0.55, muted: false)
    m.received(volume: 0.6, muted: false)
    #expect(abs(m.level - 0.65) < 0.0001 && !m.isPopupVisible)
  }

  @Test func endingTheSessionDropsWhatWasWaitingToBeSent() {
    let (m, sent) = make(volume: 0)
    m.setLevel(0.1)
    m.setLevel(0.9)
    m.sessionEnded()
    m.sessionStarted(volume: 0.3, muted: false, traits: CastVolumeTraits())
    m.setAdjusting(false)
    #expect(sent.volumes == [0.1])
    #expect(abs(m.level - 0.3) < 0.0001)
  }

  @Test func reportsBeforeASessionOrAfterItEndedAreIgnored() {
    let (m, _) = make(connected: false)
    m.received(volume: 0.9, muted: false)
    #expect(m.level == 0 && !m.isPopupVisible)
    m.sessionStarted(volume: 0.5, muted: false, traits: CastVolumeTraits())
    m.received(volume: 0.55, muted: false)
    m.sessionEnded()
    #expect(!m.isPopupVisible && !m.isConnected)
    m.received(volume: 0.9, muted: false)
    #expect(abs(m.level - 0.55) < 0.0001)
  }

  @Test func aStartingSessionShowsItsVolumeWithoutAPopup() {
    let (m, _) = make(volume: 0.65)
    #expect(abs(m.level - 0.65) < 0.0001)
    #expect(!m.isPopupVisible)
  }

  // MARK: Popup only where it can be seen

  @Test func theBackgroundNeverShowsThePopupAndLeavingClearsIt() {
    let (m, _) = make(volume: 0.4, foreground: false)
    m.phoneVolumeButtonPressed()  // a press while the app is behind
    #expect(!m.isPopupVisible)
    m.received(volume: 0.7, muted: false)  // changed on the speaker while the app is behind
    #expect(abs(m.level - 0.7) < 0.0001)  // the slider still follows
    #expect(!m.isPopupVisible)
    m.isForeground = true
    m.phoneVolumeButtonPressed()
    #expect(m.isPopupVisible)
    m.isForeground = false  // locked or switched away with the popup up
    #expect(!m.isPopupVisible)
  }

  @Test func leavingTheForegroundEndsADragThatWasCancelled() {
    let (m, sent) = make(volume: 0.4)
    m.setAdjusting(true)  // the finger went down; the system then cancelled the drag
    m.setLevel(0.5)
    m.setLevel(0.9)  // inside the throttle: waiting to be sent
    m.received(volume: 0.2, muted: false)
    #expect(m.isAdjusting && m.level == 0.9)  // reports are held back while dragging
    m.isForeground = false
    #expect(!m.isAdjusting)
    #expect(sent.volumes == [0.5, 0.9])  // the last value still reached the speaker
    // Back in front, the receiver's reports are heard again.
    m.isForeground = true
    sent.advance(2)
    m.received(volume: 0.2, muted: false)
    #expect(abs(m.level - 0.2) < 0.0001)
  }

  @Test func aSpeakerWithFixedVolumeNeverShowsThePopup() {
    let (m, _) = make(traits: CastVolumeTraits(increment: 0))
    m.phoneVolumeButtonPressed()
    #expect(!m.isPopupVisible)
  }

  @Test func noSessionNeverShowsThePopupAndEndingOneClearsIt() {
    let (m, _) = make(connected: false)
    m.phoneVolumeButtonPressed()
    #expect(!m.isPopupVisible)
    m.sessionStarted(volume: 0.4, muted: false, traits: CastVolumeTraits())
    m.phoneVolumeButtonPressed()
    #expect(m.isPopupVisible)
    m.sessionEnded()
    #expect(!m.isPopupVisible)
  }

  // MARK: Popup

  @Test func aPhoneButtonPressShowsThePopupAndAnnouncesIt() {
    let (m, sent) = make(volume: 0.4)
    let before = m.popupToken
    m.phoneVolumeButtonPressed()
    #expect(m.isPopupVisible)
    #expect(m.popupToken != before)  // the view announces the volume on each press
    #expect(sent.volumes.isEmpty)  // the press never touches the speaker
  }

  @Test func thePopupHidesThreeSecondsAfterThePress() async {
    let (m, sent) = make()
    m.phoneVolumeButtonPressed()
    await eventually { !sent.sleeper.pending.isEmpty }
    #expect(sent.sleeper.pending == [.seconds(3)])
    sent.sleeper.fire(.seconds(3))
    await eventually { !m.isPopupVisible }
    #expect(!m.isPopupVisible)
  }

  @Test func eachPressAndEachInteractionRestartsTheHideTimer() async {
    let (m, sent) = make(volume: 0.4)
    let timers: () -> Int = { sent.sleeper.pending.filter { $0 == .seconds(3) }.count }
    let cancelled: () -> Int = { sent.sleeper.cancelled.filter { $0 == .seconds(3) }.count }
    /// Lets the cancelled timer go and the new one start.
    func settle() async { for _ in 0..<100 { await Task.yield() } }
    m.phoneVolumeButtonPressed()
    await settle()
    #expect(timers() == 1 && cancelled() == 0)
    // Each of these must cancel the running timer and start a new one: a no-op fails.
    let interactions: [(String, @MainActor () -> Void)] = [
      ("a second press", { m.phoneVolumeButtonPressed() }),
      ("mute", { m.toggleMuted() }),
      ("a touch", { m.keepPopup() }),
      ("the slider", { m.setLevel(0.9) }),
    ]
    for (n, (name, act)) in interactions.enumerated() {
      act()
      await settle()
      #expect(timers() == 1, "\(name): one timer, not two")
      #expect(cancelled() == n + 1, "\(name): the previous timer was cancelled")
    }
    // Only the newest timer is alive: it hides the popup.
    sent.sleeper.fire(.seconds(3))
    await eventually { !m.isPopupVisible }
    #expect(!m.isPopupVisible)
  }

  @Test func thePopupIsHeldWhileVoiceOverIsOnItAndLetGoOnDismissal() async {
    let (m, sent) = make()
    let timers: () -> Int = { sent.sleeper.pending.filter { $0 == .seconds(3) }.count }
    func settle() async { for _ in 0..<100 { await Task.yield() } }
    m.phoneVolumeButtonPressed()
    m.setPopupHeld(true)
    await settle()
    #expect(m.isPopupVisible && timers() == 0)
    m.phoneVolumeButtonPressed()  // another press doesn't start a timer while held
    await settle()
    #expect(timers() == 0)
    m.setPopupHeld(false)
    await settle()
    #expect(timers() == 1)
    // Dismissed while held: the next popup times out as usual.
    m.setPopupHeld(true)
    m.hidePopup()
    m.phoneVolumeButtonPressed()
    await settle()
    #expect(timers() == 1)
  }

  @Test func thePopupStaysWhileTheSliderIsDraggedAndHidesAfterLettingGo() async {
    let (m, sent) = make(volume: 0.4)
    m.phoneVolumeButtonPressed()
    await eventually { sent.sleeper.pending.contains(.seconds(3)) }
    m.setAdjusting(true)  // the finger goes down: the timer stops
    await eventually { !sent.sleeper.pending.contains(.seconds(3)) }
    #expect(!sent.sleeper.pending.contains(.seconds(3)))
    sent.advance(10)
    m.setLevel(0.6)
    await eventually { !sent.sleeper.pending.contains(.seconds(3)) }
    #expect(m.isPopupVisible && !sent.sleeper.pending.contains(.seconds(3)))
    m.setAdjusting(false)  // let go: three more seconds
    await eventually { sent.sleeper.pending.contains(.seconds(3)) }
    sent.sleeper.fire(.seconds(3))
    await eventually { !m.isPopupVisible }
    #expect(!m.isPopupVisible)
  }

  @Test func theSlidersChangesReachTheSpeakerFromThePopup() {
    let (m, sent) = make(volume: 0.4)
    m.phoneVolumeButtonPressed()
    m.setAdjusting(true)
    m.setLevel(0.65)
    m.setAdjusting(false)
    #expect(sent.volumes == [0.65])
    m.toggleMuted()
    #expect(sent.muted == [true])
  }

  @Test func dismissingHidesThePopupAtOnce() async {
    let (m, sent) = make()
    m.phoneVolumeButtonPressed()
    await eventually { sent.sleeper.pending.contains(.seconds(3)) }
    m.hidePopup()
    #expect(!m.isPopupVisible)
    await eventually { !sent.sleeper.pending.contains(.seconds(3)) }  // its timer is gone
    #expect(sent.sleeper.pending.isEmpty)
    m.keepPopup()  // nothing showing: nothing to keep
    #expect(!m.isPopupVisible && sent.sleeper.pending.isEmpty)
  }
}

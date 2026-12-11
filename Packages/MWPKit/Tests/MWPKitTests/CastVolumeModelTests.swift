import Testing

@testable import MWPKit

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct CastVolumeModelTests {
  final class Sent {
    var volumes: [Float] = []
    var muted: [Bool] = []
  }

  func make(
    volume: Float = 0.4, muted: Bool = false, traits: CastVolumeTraits = CastVolumeTraits(),
    connected: Bool = true
  ) -> (CastVolumeModel, Sent) {
    let model = CastVolumeModel()
    let sent = Sent()
    model.hooks.setVolume = { sent.volumes.append($0) }
    model.hooks.setMuted = { sent.muted.append($0) }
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
    let (m, _) = make(connected: false)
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
    for _ in 0..<20 { m.step(up: true) }
    #expect(m.level == 1)
    #expect(sent.volumes.last == 1)
    for _ in 0..<5 { m.step(up: true) }  // at the top: stays
    #expect(m.level == 1)
    for _ in 0..<20 { m.step(up: false) }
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

  @Test func theSliderFollowsChangesMadeElsewhereAndFlashesThePopup() {
    let (m, sent) = make(volume: 0.4)
    m.received(volume: 0.45, muted: false)
    #expect(abs(m.level - 0.45) < 0.0001)
    #expect(m.isPopupVisible)
    #expect(sent.volumes.isEmpty)  // never sent back
    m.hidePopup(token: m.popupToken)
    #expect(!m.isPopupVisible)
    m.received(volume: 0.45, muted: false)  // nothing changed: no popup
    #expect(!m.isPopupVisible)
    m.received(volume: 0.45, muted: true)  // muted elsewhere
    #expect(m.isMuted && m.isPopupVisible)
  }

  @Test func theEchoOfAnOwnChangeNeverFlashesThePopup() {
    let (m, _) = make(volume: 0.4)
    m.setLevel(0.7)
    m.received(volume: 0.7, muted: false)
    #expect(!m.isPopupVisible)
    // A later change by someone else does.
    m.received(volume: 0.6, muted: false)
    #expect(m.isPopupVisible)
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

  // MARK: Popup timer

  @Test func aLaterFlashOwnsTheHideTimer() {
    let (m, _) = make()
    m.flashPopup()
    let first = m.popupToken
    m.flashPopup()
    m.hidePopup(token: first)  // the first flash's timer fires late
    #expect(m.isPopupVisible)
    m.hidePopup(token: m.popupToken)
    #expect(!m.isPopupVisible)
  }
}

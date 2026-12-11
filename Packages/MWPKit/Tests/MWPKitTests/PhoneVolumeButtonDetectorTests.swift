import CoreGraphics
import Foundation
import Testing

@testable import MWPKit

@Suite struct PhoneVolumeButtonDetectorTests {
  let t0 = Date(timeIntervalSince1970: 1_000)

  /// Whether the volume reported `seconds` after `t0` counts as a press.
  func isPress(_ d: inout PhoneVolumeButtonDetector, _ volume: Float, at seconds: TimeInterval)
    -> Bool
  {
    d.changed(to: volume, now: t0.addingTimeInterval(seconds))
  }

  @Test func aChangeAfterTheQuietPeriodIsAPress() {
    var d = PhoneVolumeButtonDetector()
    d.rebaseline(volume: 0.5, now: t0)
    #expect(isPress(&d, 0.5625, at: 1))
    #expect(isPress(&d, 0.5, at: 1.1))  // down again
  }

  @Test func theSameVolumeIsNotAPress() {
    var d = PhoneVolumeButtonDetector()
    d.rebaseline(volume: 0.5, now: t0)
    #expect(!isPress(&d, 0.5, at: 1))
  }

  @Test func activatingTheSessionOrChangingRouteSettlesFirst() {
    var d = PhoneVolumeButtonDetector()
    d.rebaseline(volume: 0.5, now: t0)
    // The new route's own volume arrives just after: not a press, and it is the new baseline.
    #expect(!isPress(&d, 0.8, at: 0.2))
    #expect(!isPress(&d, 0.8, at: 1))
    #expect(isPress(&d, 0.85, at: 1.1))
  }

  @Test func aRouteChangeRestartsTheQuietPeriod() {
    var d = PhoneVolumeButtonDetector()
    d.rebaseline(volume: 0.5, now: t0)
    #expect(isPress(&d, 0.6, at: 2))
    d.rebaseline(volume: 0.6, now: t0.addingTimeInterval(3))  // AirPods connected
    #expect(!isPress(&d, 0.3, at: 3.3))
    #expect(isPress(&d, 0.35, at: 3.6))
  }
}

@Suite struct PopupTouchRouterTests {
  let inside = CGPoint(x: 100, y: 80)
  let outside = CGPoint(x: 100, y: 400)

  func make(frame: CGRect = CGRect(x: 20, y: 60, width: 300, height: 56)) -> PopupTouchRouter {
    var r = PopupTouchRouter()
    r.popupFrame = frame
    return r
  }

  @Test func theWindowTakesATouchOnThePopupOnly() {
    var r = make()
    #expect(r.route(at: inside, timestamp: 1) == .popup)
    #expect(r.route(at: outside, timestamp: 2) == .dismiss)
  }

  @Test func withNoPopupEverythingPassesThroughAndNothingDismisses() {
    var r = make(frame: .zero)
    #expect(r.route(at: inside, timestamp: 1) == .passThrough)
    #expect(r.route(at: outside, timestamp: 2) == .passThrough)
  }

  @Test func oneTouchDismissesOnceHoweverOftenItIsHitTested() {
    var r = make()
    #expect(r.route(at: outside, timestamp: 5) == .dismiss)
    #expect(r.route(at: outside, timestamp: 5) == .passThrough)
    #expect(r.route(at: CGPoint(x: 101, y: 401), timestamp: 5) == .passThrough)
    #expect(r.route(at: outside, timestamp: 6) == .dismiss)  // the next touch
  }

  @Test func somethingThatIsNotATouchNeverDismisses() {
    var r = make()
    #expect(r.route(at: outside, timestamp: nil) == .passThrough)
    #expect(r.route(at: outside, timestamp: 7) == .dismiss)
  }

  @Test func aTouchOnThePopupDoesNotUseUpTheNextOutsideOne() {
    var r = make()
    #expect(r.route(at: inside, timestamp: 8) == .popup)
    #expect(r.route(at: outside, timestamp: 9) == .dismiss)
  }
}

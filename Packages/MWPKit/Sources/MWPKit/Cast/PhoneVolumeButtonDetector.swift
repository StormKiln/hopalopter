import Foundation

/// Tells a press of the phone's volume buttons from the other things that change the phone's
/// output volume (`AVAudioSession.outputVolume`): activating the audio session, and a route
/// change (AirPods, a car's Bluetooth, wired headphones, each with a volume of its own). The app
/// feeds it the volume and the output route at those moments (`rebaseline`) and with every
/// change the system reports (`changed`). A change that arrives with a different route than the
/// baseline's is a route change, whichever of the two notifications iOS posted first.
public struct PhoneVolumeButtonDetector: Sendable {
  /// Seconds after a re-baseline during which changes are taken for the system settling, not
  /// for a press.
  public static let quietPeriod: TimeInterval = 0.5

  private var last: Float
  private var route: [String]
  private var quietUntil: Date?

  public init(volume: Float = 0, route: [String] = []) {
    last = volume
    self.route = route
  }

  /// The session just became active, or the route changed: `volume` and `route` (the output
  /// ports' UIDs) are the new starting point, and changes for a moment are not presses.
  public mutating func rebaseline(volume: Float, route: [String], now: Date) {
    last = volume
    self.route = route
    quietUntil = now.addingTimeInterval(Self.quietPeriod)
  }

  /// The system reported `volume`, with the output `route` as it is now. True for a press (a
  /// change, on the same route, outside the quiet period).
  public mutating func changed(to volume: Float, route: [String], now: Date) -> Bool {
    guard route == self.route else {
      rebaseline(volume: volume, route: route, now: now)
      return false
    }
    guard volume != last else { return false }
    last = volume
    if let until = quietUntil, now < until { return false }
    return true
  }
}

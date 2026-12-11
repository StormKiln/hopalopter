import Foundation

/// Tells a press of the phone's volume buttons from the other things that change the phone's
/// output volume (`AVAudioSession.outputVolume`): activating the audio session, and a route
/// change (AirPods, a car's Bluetooth, wired headphones, each with a volume of its own). The app
/// feeds it the volume at those moments (`rebaseline`) and every change the system reports
/// (`changed`).
public struct PhoneVolumeButtonDetector: Sendable {
  /// Seconds after a re-baseline during which changes are taken for the system settling, not
  /// for a press.
  public static let quietPeriod: TimeInterval = 0.5

  private var last: Float
  private var quietUntil: Date?

  public init(volume: Float = 0) { last = volume }

  /// The session just became active, or the route changed: `volume` is the new starting point,
  /// and changes for a moment are not presses.
  public mutating func rebaseline(volume: Float, now: Date) {
    last = volume
    quietUntil = now.addingTimeInterval(Self.quietPeriod)
  }

  /// The system reported `volume`. True for a press (a change, outside the quiet period).
  public mutating func changed(to volume: Float, now: Date) -> Bool {
    guard volume != last else { return false }
    last = volume
    if let until = quietUntil, now < until { return false }
    return true
  }
}

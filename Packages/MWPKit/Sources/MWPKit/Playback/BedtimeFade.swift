import Foundation

/// The volume fade over the last minute of a bedtime's final story (`.stories(n)`).
///
/// The volume follows the square of the time left, not the time left itself: the ear hears
/// loudness roughly by ratio, so a straight line in volume would seem to do little for most of
/// the minute and then drop away at the end.
///
/// The volume is a plain function of where the story is, so it follows seeks, pauses and speed
/// changes with no clock of its own: the engine sets it from the player's position ticks.
public enum BedtimeFade {
  /// The fade lasts this long (wall time) before the end of the story.
  public static let seconds: Double = 60

  /// The volume at `position` in a story of `duration` seconds played at `rate`: 1 until
  /// `seconds` of wall time (not story time) remain, then falling to 0 at the end along
  /// (time left / `seconds`)². A story shorter than that fades over its whole length. 1 when the
  /// length is unknown.
  public static func volume(position: Double, duration: Double, rate: Float) -> Float {
    guard duration > 0, duration.isFinite, position.isFinite, rate > 0 else { return 1 }
    let speed = Double(rate)
    let window = min(seconds, duration / speed)
    let remaining = max(0, (duration - position) / speed)
    let fraction = remaining >= window ? 1 : remaining / window
    return Float(fraction * fraction)
  }
}

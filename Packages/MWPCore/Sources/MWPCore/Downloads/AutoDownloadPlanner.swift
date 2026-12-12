import Foundation

/// Which stories should be on the device: for every listener, the story they are on and the next
/// few after it, in library order. Pure: it reads nothing, downloads nothing and has no state;
/// the same inputs always give the same plan. It does not know what is already downloaded, what
/// the disk can hold or whether cellular is allowed: the caller diffs the plan against the files
/// it has and applies those rules.
///
/// Whose places count: every profile that is not deleted, not only the listeners selected on
/// this device. Devices are shared (the iPad by day, the phone at night), and a few stories per
/// profile cost little. A deleted profile contributes nothing, and neither does a place for a
/// profile that is not in `profiles`.
///
/// A profile's window starts where `PlaybackEngine.continueTarget` would resume it:
/// - no place at all (never played): the first story of the library;
/// - the story it was on, unless it was heard to the end (a listen recorded and the saved place
///   back at 0:00), when the window starts at the story after it, as Continue does;
/// - a story that has left the catalog, or has no place in the library order, gives nothing to
///   anchor on, so the profile contributes nothing (Continue shows no card for it either);
/// - heard to the end of the library's last story: nothing is left, so nothing is planned.
///
/// The window runs on in library order across seasons and into the next collection, as playback
/// does, and stops at the library's end. It is `window` stories for each profile, counting a
/// story another profile has already claimed: overlapping windows do not push the later profile
/// further on.
///
/// Order: profiles by `sortOrder` (then id), each profile's stories in the order they will be
/// needed, a story listed at its first use. So the first profile's stories come first.
public enum AutoDownloadPlanner {
  /// How many stories each profile has downloaded ahead, the current story included.
  public static let defaultWindow = 3

  /// Where one profile is, as `ProfileState` and the saved progress and listens say. A profile
  /// with no `Place` has never played anything.
  public struct Place: Sendable, Equatable {
    /// `ProfileState.lastEpisodeId`.
    public var episodeId: String
    /// The saved position in that story, in seconds (0 when none is saved).
    public var positionSec: Double
    /// Whether the profile has a listen recorded for that story.
    public var hasListened: Bool

    public init(episodeId: String, positionSec: Double, hasListened: Bool) {
      self.episodeId = episodeId
      self.positionSec = positionSec
      self.hasListened = hasListened
    }

    /// Heard to the end: the finished story saves position 0 and records a listen (the rule
    /// `PlaybackEngine.continueTarget` uses).
    var isFinished: Bool { hasListened && positionSec <= 0 }
  }

  /// The story ids to keep on the device, in the order they will be needed, each once.
  /// - Parameters:
  ///   - index: the catalog; nil (not loaded yet) plans nothing.
  ///   - profiles: the family's profiles; deleted ones are ignored.
  ///   - places: each profile's place by profile id; a profile with none starts at the beginning.
  ///   - window: stories per profile; 0 or less plans nothing.
  public static func plan(
    index: CatalogIndex?, profiles: [Profile], places: [String: Place],
    window: Int = defaultWindow
  ) -> [String] {
    guard let index, window > 0 else { return [] }
    let live = profiles.filter { !$0.deleted }
      .sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }
    var seen = Set<String>()
    var plan: [String] = []
    for profile in live {
      var next = firstStory(of: places[profile.id], in: index)
      var taken = 0
      while taken < window, let episode = next {
        if seen.insert(episode.id).inserted { plan.append(episode.id) }
        taken += 1
        next = index.nextEpisode(after: episode.id)
      }
    }
    return plan
  }

  /// The first story of a profile's window; nil when it has none.
  private static func firstStory(of place: Place?, in index: CatalogIndex) -> Episode? {
    guard let place else { return index.firstEpisode }
    // `inLibraryOrder` drops a story that is not in the catalog or has no place in the library.
    guard let current = index.inLibraryOrder([place.episodeId]).first else { return nil }
    return place.isFinished ? index.nextEpisode(after: current.id) : current
  }
}

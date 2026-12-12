import Foundation
import MWPCore
import Observation

/// What the automatic downloader asks of the download manager.
@MainActor public protocol AutoDownloadQueue: AnyObject {
  /// Each story's download state, as `DownloadManager.state`.
  var state: [String: DownloadState] { get }
  /// Queues the stories ahead of everything waiting, without bringing back a story the user
  /// removed (`DownloadManager.downloadAutomatically`).
  func downloadAutomatically(episodes: [Episode]) async
  /// Whether the user removed this story on purpose and has not asked for it since.
  func isRemovedByUser(_ id: String) -> Bool
}

/// Free and total bytes on the volume the audio lives on.
public struct VolumeSpace: Sendable, Equatable {
  public var available: Int64
  public var total: Int64

  public init(available: Int64, total: Int64) {
    self.available = available
    self.total = total
  }

  /// The volume `url` is on; nil when the system won't say. `available` counts what the system
  /// would free for important use (purgeable caches), as its own storage screen does.
  public static func read(at url: URL) -> VolumeSpace? {
    guard
      let values = try? url.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
      ]),
      let available = values.volumeAvailableCapacityForImportantUsage,
      let total = values.volumeTotalCapacity
    else { return nil }
    return VolumeSpace(available: available, total: Int64(total))
  }
}

/// Why automatic downloads are or are not going ahead, for the Family tab.
public enum AutoDownloadStatus: Sendable, Equatable {
  /// The switch is off.
  case off
  /// Nothing stops it: what is missing is queued (and starts when the connection allows it),
  /// or nothing is missing.
  case ready
  case lowPowerMode
  case notEnoughSpace
}

/// Keeps every listener's next stories on the device: the story each profile is on and the next
/// few after it (`AutoDownloadPlanner`), fetched in the background so the next story never has to
/// stream. It replaces downloading a whole collection when its first story plays; "Download
/// everything" and removing a collection are still the user's to ask for.
///
/// It runs (`requestRun`) after launch, after a sync, when a story starts and when one ends, when
/// the app comes back, and when a setting or the device's condition changes. Runs never overlap:
/// one that is asked for while another is going is made once more when that one is done.
///
/// A run reads each listener's place from the store, plans, and compares the plan with the files
/// on the device. If anything is missing it stops for Low Power Mode, or when less than
/// `AutoDownloadSpace` would be left once it is fetched, and says why (`status`); otherwise it
/// asks the manager for the missing stories. Nothing is ever deleted here. Connection rules
/// (Wi-Fi only, offline) are the manager's: stories wait in its queue.
@MainActor @Observable public final class AutoDownloader {
  public static let enabledKey = "mwp.downloads.keepNextReady"
  public static let windowKey = "mwp.downloads.window"
  public static let windowRange = 1...5

  /// "Keep the next stories ready". On by default.
  public var isEnabled: Bool {
    didSet {
      guard isEnabled != oldValue else { return }
      defaults.set(isEnabled, forKey: Self.enabledKey)
      requestRun()
    }
  }

  /// Stories kept ready for each listener, the one they are on included (1 to 5).
  public var window: Int {
    didSet {
      let clamped = min(max(window, Self.windowRange.lowerBound), Self.windowRange.upperBound)
      if clamped != window { window = clamped }
      guard window != oldValue else { return }
      defaults.set(window, forKey: Self.windowKey)
      requestRun()
    }
  }

  public private(set) var status: AutoDownloadStatus

  @ObservationIgnored private let queue: any AutoDownloadQueue
  @ObservationIgnored private let files: any LocalFileResolving
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let index: @MainActor () -> CatalogIndex?
  @ObservationIgnored private let isLowPowerMode: @MainActor () -> Bool
  @ObservationIgnored private let space: @MainActor () -> VolumeSpace?
  @ObservationIgnored private let log: @Sendable (String) -> Void
  /// The first sync has finished, so the profiles and places on this device are the family's
  /// (see `syncFinished`).
  @ObservationIgnored private var syncSettled = false
  @ObservationIgnored private var running = false
  @ObservationIgnored private var rerun = false
  /// Background runs started by `requestRun` that have not finished (tests wait for it to be 0).
  @ObservationIgnored private var requested = 0
  var isBusy: Bool { running || requested > 0 }

  public init(
    queue: any AutoDownloadQueue, files: any LocalFileResolving, store: any FamilyStore,
    defaults: UserDefaults = .standard, index: @escaping @MainActor () -> CatalogIndex?,
    isLowPowerMode: @escaping @MainActor () -> Bool = { false },
    space: @escaping @MainActor () -> VolumeSpace?,
    log: @escaping @Sendable (String) -> Void = DownloadLog.system
  ) {
    self.queue = queue
    self.files = files
    self.store = store
    self.defaults = defaults
    self.index = index
    self.isLowPowerMode = isLowPowerMode
    self.space = space
    self.log = log
    let enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    isEnabled = enabled
    let saved = defaults.object(forKey: Self.windowKey) as? Int ?? AutoDownloadPlanner.defaultWindow
    window = min(max(saved, Self.windowRange.lowerBound), Self.windowRange.upperBound)
    status = enabled ? .ready : .off
  }

  /// The first sync run has finished (whatever it found, offline included): from now on the
  /// profiles and places in the store can be trusted. Before that a profile or a place that is
  /// still on its way would read as "never played" and plan the first stories of the library, so
  /// no run happens. Starts the first run.
  public func syncFinished() {
    guard !syncSettled else { return }
    syncSettled = true
    requestRun()
  }

  /// Runs in the background (see `run`).
  public func requestRun() {
    requested += 1
    Task {
      await run()
      requested -= 1
    }
  }

  /// Plans and queues what is missing. Returns when this run is done; a run asked for while one
  /// is going returns at once, and is made when the going one finishes. Does nothing before
  /// `syncFinished`.
  public func run() async {
    guard syncSettled else { return }
    if running {
      rerun = true
      return
    }
    running = true
    defer { running = false }
    repeat {
      rerun = false
      await runOnce()
    } while rerun
  }

  private func runOnce() async {
    guard isEnabled else {
      status = .off
      return
    }
    guard let index = index() else { return }
    let profiles: [Profile]
    do {
      profiles = try await store.profiles()
    } catch {
      log("auto downloads: reading the profiles failed")
      return
    }
    // A profile whose place can't be read is left out of the plan for this run: passing it with
    // no place would mean "never played" and plan the first stories of the library for it.
    var readable: [Profile] = []
    var places: [String: AutoDownloadPlanner.Place] = [:]
    for profile in profiles where !profile.deleted {
      do {
        if let place = try await place(of: profile.id) { places[profile.id] = place }
        readable.append(profile)
      } catch {
        log("auto downloads: reading a listener's place failed, skipping them this run")
      }
    }
    let plan = AutoDownloadPlanner.plan(
      index: index, profiles: readable, places: places, window: window)

    var missing: [Episode] = []
    var needed: Int64 = 0
    for id in plan {
      guard let episode = index.episode(id), !queue.isRemovedByUser(id) else { continue }
      if await files.localURL(for: episode) != nil { continue }
      missing.append(episode)
      switch queue.state[id] {
      case .queued?, .downloading?: break  // already on its way: its room is being taken
      default: needed += episode.sizeBytes
      }
    }
    guard isEnabled else {  // switched off while the plan was read
      status = .off
      return
    }
    guard !missing.isEmpty else {
      status = .ready
      return
    }
    guard !isLowPowerMode() else {
      status = .lowPowerMode
      return
    }
    guard let space = space(),
      AutoDownloadSpace.hasRoom(needing: needed, available: space.available, total: space.total)
    else {
      status = .notEnoughSpace
      return
    }
    status = .ready
    await queue.downloadAutomatically(episodes: missing)
  }

  /// Where the profile is, as `PlaybackEngine.continueTarget` reads it; nil when it has never
  /// played. Throws when the store can't be read.
  private func place(of profileId: String) async throws -> AutoDownloadPlanner.Place? {
    guard let state = try await store.state(profileId: profileId) else { return nil }
    let progress = try await store.progress(profileId: profileId, episodeId: state.lastEpisodeId)
    let listens = try await store.listenCount(profileId: profileId, episodeId: state.lastEpisodeId)
    return AutoDownloadPlanner.Place(
      episodeId: state.lastEpisodeId, positionSec: progress?.positionSec ?? 0,
      hasListened: listens > 0)
  }
}

import Foundation
import MWPCore
import Observation

/// One coloured dot group on a story row: one listener's listen count.
public struct ListenDots: Sendable, Equatable, Identifiable {
  public static let maxDots = 4
  public var profileId: String
  public var colorHex: String
  /// Listens, capped at `maxDots`.
  public var count: Int
  public var id: String { profileId }
}

public struct SeasonChip: Sendable, Equatable, Identifiable {
  public var id: String
  public var number: Int
  public var title: String
}

public struct StoryRow: Sendable, Equatable, Identifiable {
  public var id: String
  public var number: Int
  public var title: String
  /// The story's description, nil when it has none.
  public var description: StoryDescription?
  /// "17 min"
  public var durationText: String
  /// 0...1: the furthest saved place among the current listeners (the bar shows
  /// "where you are", not the earliest place a tap would resume at).
  public var progress: Double
  /// "9 min left" while in progress (0 < progress < 1); otherwise nil.
  public var remainingText: String?
  /// One entry per current listener, in selection order.
  public var dots: [ListenDots]
  public var download: DownloadState?
  public var isNowPlaying: Bool
}

/// One story's saved place and listen counts for the current listeners: what a list row shows.
struct StoryProgress: Sendable, Equatable {
  var progress: Double
  var remainingText: String?
  var dots: [ListenDots]

  /// `progress` is the furthest saved place among `listeners` (the bar shows "where you
  /// are", not the earliest place a tap would resume at); `dots` has one entry per listener.
  static func load(_ episode: Episode, listeners: [Profile], store: any FamilyStore) async
    -> StoryProgress
  {
    var furthest = 0.0
    var dots: [ListenDots] = []
    for p in listeners {
      if let pos = await FamilyReads.position(store, p.id, episode.id) {
        furthest = max(furthest, pos)
      }
      let n = await FamilyReads.listenCount(store, p.id, episode.id)
      dots.append(
        ListenDots(
          profileId: p.id, colorHex: p.avatar.colorHex, count: min(max(0, n), ListenDots.maxDots)))
    }
    let duration = episode.durationSec
    let progress = duration > 0 ? min(1, max(0, furthest / duration)) : 0
    return StoryProgress(
      progress: progress,
      remainingText: progress > 0 && progress < 1 ? StoryText.shortLeft(duration - furthest) : nil,
      dots: dots)
  }
}

/// A collection's screen: season chips and the selected season's stories.
@MainActor @Observable public final class CollectionModel {
  public let collectionId: String
  public private(set) var seasons: [SeasonChip] = []
  public private(set) var selectedSeasonId: String?

  @ObservationIgnored private let catalog: CatalogStore
  @ObservationIgnored private let engine: PlaybackEngine
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let profiles: ProfileService
  @ObservationIgnored private let selection: ListenerSelection
  @ObservationIgnored private let downloadState: @MainActor (String) -> DownloadState?
  /// Bumped by every `refresh()`, so a stale overlapping refresh drops its results.
  @ObservationIgnored private var generation = 0
  /// A season to open once the seasons are loaded (`show(season:)` before the first refresh).
  @ObservationIgnored private var pendingSeasonId: String?
  /// Store-backed row data per season; download and now-playing are read live in `rows`.
  private var loaded: [String: [StoryRow]] = [:]

  /// `downloadState` is usually `{ downloads.state[$0] }` (reads `DownloadManager.state`,
  /// so views update as downloads progress).
  public init(
    collectionId: String, catalog: CatalogStore, engine: PlaybackEngine,
    store: any FamilyStore, profiles: ProfileService, selection: ListenerSelection,
    downloadState: @escaping @MainActor (String) -> DownloadState?
  ) {
    self.collectionId = collectionId
    self.catalog = catalog
    self.engine = engine
    self.store = store
    self.profiles = profiles
    self.selection = selection
    self.downloadState = downloadState
  }

  public var title: String { catalog.index?.collection(collectionId)?.title ?? "" }
  public var subtitle: String? { catalog.index?.collection(collectionId)?.subtitle }
  public var artworkURL: URL? {
    catalog.artworkURL(catalog.index?.collection(collectionId)?.artwork)
  }

  /// A story to bring into view (the screen scrolls to it), and which request this is: asking
  /// for the same story twice is two requests. It is cleared when the screen has scrolled, when
  /// another season is picked, and when no screen of this collection is left.
  public struct Reveal: Sendable, Equatable {
    public var episodeId: String
    public var serial: Int
  }
  public private(set) var reveal: Reveal?

  /// How long a request outlives the last screen of this collection: a screen replacing
  /// another (a tab switch, "Go to Season" from a collection that is open elsewhere) appears
  /// about when the old one goes.
  @ObservationIgnored var revealGrace: Duration = .milliseconds(600)
  @ObservationIgnored private var screensOnShow = 0

  public var selectedSeason: SeasonChip? { seasons.first { $0.id == selectedSeasonId } }

  /// The selected season's stories in story order.
  public var rows: [StoryRow] {
    guard let id = selectedSeasonId else { return [] }
    return (loaded[id] ?? []).map { row in
      var live = row
      live.download = downloadState(row.id)
      live.isNowPlaying = engine.current?.id == row.id
      return live
    }
  }

  public func selectSeason(_ id: String) {
    guard seasons.contains(where: { $0.id == id }) else { return }
    selectedSeasonId = id
    reveal = nil  // a story of another season isn't wanted any more
  }

  /// A screen of this collection came on screen / went off. When the last one has gone, a
  /// request that was never scrolled to is dropped, so coming back later doesn't jump.
  public func screenDidAppear() { screensOnShow += 1 }

  public func screenDidDisappear() {
    screensOnShow = max(0, screensOnShow - 1)
    guard screensOnShow == 0, let pending = reveal else { return }
    Task { @MainActor [weak self, grace = revealGrace] in
      try? await Task.sleep(for: grace)
      // Only the request that was waiting: a newer one (another Go to Season) is still wanted.
      if let self, self.screensOnShow == 0, self.reveal == pending { self.reveal = nil }
    }
  }

  /// Opens a season (now, or once the seasons load: it overrides the default and an earlier pick)
  /// and asks the screen to scroll to one of its stories. Unknown ids are ignored.
  public func show(season id: String?, episode episodeId: String?) {
    if let id {
      if seasons.contains(where: { $0.id == id }) {
        selectedSeasonId = id
        pendingSeasonId = nil
      } else {
        pendingSeasonId = id
      }
    }
    if let episodeId { reveal = Reveal(episodeId: episodeId, serial: (reveal?.serial ?? 0) + 1) }
  }

  /// The screen scrolled to this request: it is done (a newer request is kept).
  public func revealed(_ request: Reveal) {
    if reveal == request { reveal = nil }
  }

  /// Loads seasons and per-listener progress. The selected season defaults to the continue
  /// target's season when it's in this collection, else the first; a season the user already
  /// picked is kept while it still exists.
  /// Overlapping calls are coalesced: only the most recently started refresh publishes.
  public func refresh() async {
    generation += 1
    let token = generation
    guard let index = catalog.index else {
      seasons = []
      selectedSeasonId = nil
      loaded = [:]
      return
    }
    let seasonList = index.seasons(inCollection: collectionId)
    let chips = seasonList.map { SeasonChip(id: $0.id, number: $0.number, title: $0.title) }

    let byId = Dictionary(profiles.profiles.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let listeners = selection.selectedIds.compactMap { byId[$0] }
    var result: [String: [StoryRow]] = [:]
    for season in seasonList {
      var rows: [StoryRow] = []
      for episode in index.episodes(inSeason: season.id) {
        let place = await StoryProgress.load(episode, listeners: listeners, store: store)
        rows.append(
          StoryRow(
            id: episode.id, number: episode.number, title: episode.title,
            description: StoryDescription(episode.description),
            durationText: StoryText.shortDuration(episode.durationSec),
            progress: place.progress, remainingText: place.remainingText,
            dots: place.dots, download: nil, isNowPlaying: false))
      }
      result[season.id] = rows
    }
    let target = await engine.continueTarget()
    guard token == generation else { return }
    seasons = chips
    loaded = result

    if let want = pendingSeasonId {
      pendingSeasonId = nil
      if seasons.contains(where: { $0.id == want }) {
        selectedSeasonId = want
        return
      }
    }
    if let current = selectedSeasonId, seasons.contains(where: { $0.id == current }) { return }
    if let target, seasons.contains(where: { $0.id == target.episode.seasonId }) {
      selectedSeasonId = target.episode.seasonId
    } else {
      selectedSeasonId = seasons.first?.id
    }
  }
}

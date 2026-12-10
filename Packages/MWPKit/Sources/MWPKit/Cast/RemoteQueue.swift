import Foundation
import MWPCore

/// The queue a Cast receiver is given. The Default Media Receiver has no queue of its own and
/// no way to ask the phone for the next story, so the phone hands it the stories to come:
/// with the app suspended (phone locked) the speaker still goes on to the next one.
public enum RemoteQueue {
  /// The most items one queue holds, the current story included.
  public static let maxItems = 50

  /// `episode`, then the stories after it in library order (crossing seasons and on into the
  /// next collection), stopping after the library's last story or after `maxItems`.
  public static func episodes(startingAt episode: Episode, index: CatalogIndex) -> [Episode] {
    var queue = [episode]
    while queue.count < maxItems, let next = index.nextEpisode(after: queue[queue.count - 1].id) {
      queue.append(next)
    }
    return queue
  }

  /// `episodes(startingAt:index:)` as receiver items: the keyed URL and the metadata the
  /// receiver shows for each.
  ///
  /// The sleep timer can't be left to the phone: with the app suspended nothing would stop a
  /// queue of 50 stories. `.endOfStory` makes the receiver pause on reaching the second item;
  /// `.minutes` sends nothing after the story (the phone's timer may never get to run), so the
  /// speaker stops at the end of this story.
  public static func items(
    startingAt episode: Episode, index: CatalogIndex, endpoint: ContentEndpoint,
    sleepTimer: SleepTimerMode = .off
  ) -> [AudioQueueItem] {
    var items = episodes(startingAt: episode, index: index).map {
      item(for: $0, index: index, endpoint: endpoint)
    }
    switch sleepTimer {
    case .off: break
    case .endOfStory: if items.count > 1 { items[1].autoplay = false }
    case .minutes: items.removeSubrange(1...)
    }
    return items
  }

  static func item(
    for episode: Episode, index: CatalogIndex?, endpoint: ContentEndpoint
  ) -> AudioQueueItem {
    let meta = PlaybackEngine.itemMetadata(for: episode, index: index, endpoint: endpoint)
    return AudioQueueItem(
      episodeId: episode.id, url: endpoint.url(for: episode.audioPath), title: meta.title,
      subtitle: meta.subtitle, artworkURL: meta.artworkURL)
  }
}

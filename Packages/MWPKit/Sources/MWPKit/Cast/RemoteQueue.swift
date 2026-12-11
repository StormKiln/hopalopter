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
  ///
  /// With a `list` that holds `episode`, the stories after it in the list instead, stopping at
  /// the list's end (nothing of the library follows). A list that doesn't hold `episode` (a
  /// story chosen outside it) is ignored.
  public static func episodes(
    startingAt episode: Episode, index: CatalogIndex, list: PlayList? = nil
  ) -> [Episode] {
    if let list, list.contains(episode.id) {
      return [episode] + list.following(episode.id, index: index).prefix(maxItems - 1)
    }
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
  /// speaker stops at the end of this story. `.stories(n)` is end of story moved up the queue:
  /// the receiver pauses on reaching the first story after the Nth. `storyNumber` is the number
  /// of `episode` in the run (the engine's `SleepTimer.storiesStarted`; 0 or 1 for the first),
  /// so n - storyNumber more stories play after it. At or past n it is the last story: the stop
  /// is the second item, as for end of story. The stories after the stop stay in the queue (as
  /// for end of story), for someone who plays on from the speaker. The same holds for a `list`:
  /// the stop is the flag on the list's item after the Nth.
  public static func items(
    startingAt episode: Episode, index: CatalogIndex, endpoint: ContentEndpoint,
    sleepTimer: SleepTimerMode = .off, storyNumber: Int = 1, list: PlayList? = nil
  ) -> [AudioQueueItem] {
    var items = episodes(startingAt: episode, index: index, list: list).map {
      item(for: $0, index: index, endpoint: endpoint)
    }
    switch sleepTimer {
    case .off: break
    case .endOfStory: if items.count > 1 { items[1].autoplay = false }
    case .minutes: items.removeSubrange(1...)
    case .stories(let n):
      let stop = max(1, n - max(1, storyNumber) + 1)
      if items.count > stop { items[stop].autoplay = false }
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

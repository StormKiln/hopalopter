# Single-story downloads (manual checks)

`DownloadManager` can fetch and remove one story at a time (#72), and it remembers what it was
asked to fetch until the file is installed. There is no screen for it yet (the Storage screen and
"Keep the next stories ready" is #73, see `auto-downloads.md`), so the unit tests carry most of the checking. This
note lists what they cover and what only a real device can show.

Unit tests (MWPKit, `make kit-test`): `DownloadManagerTests` in `DownloadTests.swift`
(single-story downloads, remove, failures remembered, Wi-Fi rule, the pending file),
`DownloadResumerTests` (the resumer asks for pending stories before collections) and
`PlaybackEngineTests.theStoryPlayingFromThisDeviceIsInUseUntilItEnds` (the engine's answer to "is
this file open").

## Rules

- `download(episodes:priority:)` queues stories in the order given, two at a time, each verified
  by sha256. `.high` goes ahead of what is waiting, `.normal` behind it. Stories already on the
  device or already queued are not fetched again. The collection calls (`ensureCollection`,
  `prefetchUnlessRemoved`, `downloadEverything`) use it.
- `remove(episodeId:)` cancels the story's download if it is running or queued, deletes its file
  and manifest entry, and clears its state, so `usage()` drops by its size. It is refused
  (`.inUse`) for the stories in `PlaybackEngine.episodesInUse`: the one loaded (playing or paused,
  also on a speaker, since it can come back to this device) and the one being started. A story
  that has ended on its own is not in use. A removal wins over a download requested before it,
  even one still waiting its turn in the queue. If the story starts playing while the removal is
  waiting, the file is kept and `.inUse` is returned.
- A story removed one by one stays removed (saved under `mwp.downloads.removedStories` in the
  app's defaults) until the user downloads it again with `download(episodes:)` or "Download
  everything". `resumeIfIncomplete`, `prefetchUnlessRemoved` and `ensureCollection` skip it, so
  playback streams it; a collection whose only gap is removed stories counts as complete.
  `download(episodes:)` clears the mark, so the automatic downloader uses
  `downloadAutomatically(episodes:)` instead, which leaves marks alone (`auto-downloads.md`). `resumePending` forgets pending records of marked stories and marks of
  stories that left the catalog, and adoption cancels a running task of a marked story.
- A story is saved to `pending.json` next to the audio manifest when it is queued, and the
  failure is saved with it when it fails (network, HTTP 403 from a rotated audio key, bad
  checksum, storage). It is dropped when the file installs or the story is removed. At launch, when
  the app becomes active (at most every five minutes) and when the audio key changes, the resumer
  calls `resumePending`, which queues every saved story that is still in the catalog and has no
  file. Stories that left the catalog are forgotten. Network and HTTP failures (403 included) are
  retried every time; a bad checksum only once the catalog's sha for the story has changed; a
  storage failure at the next launch, or once free space has grown by the story's size since it
  failed. The collection pass (`resumeIfIncomplete`, `shouldRetry` too) follows the same rules:
  such stories are neither counted as failed nor queued again. The app no longer runs the
  collection pass (see `auto-downloads.md`). An empty catalog prunes nothing (neither the pending
  list nor the removal marks). A download that was delivered after a relaunch for a story the
  user removed is not installed.
- Wi-Fi only: with "Allow cellular" off, nothing starts unless the connection is Wi-Fi (or
  wired); stories wait as `.queued`. A Personal Hotspot counts as cellular. They start when Wi-Fi
  arrives, or when the switch is turned on. Offline also waits. Requests also set
  `allowsExpensiveNetworkAccess` from the same switch. The app reads the path from
  `NetworkReachability`, which assumes offline until the first path update (a moment after launch).
  Downloads already running when the connection changes are left to URLSession. Turning "Allow
  cellular" on or off stops a running download made under the other setting and queues it again
  under the new one (a download picked up from an earlier launch can't be made again here: it is stopped, and
  fetched again from `pending.json` by `resumePending`, or by the automatic downloader).

## On a device

1. **Interrupted.** Start "Download everything" (Family tab), force-quit the app right away, and
   open it again. The downloads continue, and Family shows the storage total growing. Stories that
   had finished stay.
2. **Wi-Fi only.** Turn "Allow cellular" off, switch Wi-Fi off (cellular on) and start a download:
   nothing is fetched (no cellular data used in Settings). Switch Wi-Fi on: it starts at once.
   Turn cellular allowed on while on cellular: it starts at once.
3. **Rotated key.** Pair, start downloads, then rotate the audio key from the admin side. Failed
   stories (HTTP 403) come back once the new key arrives, without relaunching.
4. **Playing story.** Remove has no screen yet; its refusal for the open story is covered by the
   unit test only.

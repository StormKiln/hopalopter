# Keep the next stories ready (manual checks)

The device keeps each listener's current story and the next few downloaded (#73), so the next
story never has to stream. It replaces "the whole collection downloads when its first story plays"
(spec section 8, changed in section 16). "Download everything" and removing a collection are
unchanged.

Unit tests: `AutoDownloaderTests` and `DownloadManagerTests` (MWPKit, `make kit-test`),
`AutoDownloadSpaceTests` and `AutoDownloadPlannerTests` (MWPCore, `make core-test`),
`DownloadResumerTests`, `SyncEngineTests` (`onRunFinished`) and `PlaybackEngineTests`
(`onPlaceChanged`). UI tests: `AutoDownloadTests` (`make app-test-repeat ONLY=AutoDownloadTests`).

## Rules

- **What**: for every profile that is not deleted (not only the selected listeners), the story it is
  on and the next ones in library order, `window` stories in all (1 to 5, default 3), then
  compared with the files on the device. Listeners' next stories come before anyone's second.
  A profile heard to the end of a story starts at the one after it; one that has never played
  starts at the first story. Nothing is ever deleted by this.
- **When** (`AutoDownloader.requestRun`): after launch, after a sync that changed something, when a
  story starts, when one is heard to the end, when the app comes back to the front, when the
  catalog or audio key reloads, when Low Power Mode changes, and when a setting changes. Runs never
  overlap; one asked for during another is made again afterwards.
- **After the first sync** (`SyncEngine.onRunFinished`): before it has finished, profiles and
  places may still be arriving and would read as "never played". A listener whose place cannot be
  read is skipped for that run, not started from the first story. The gate closes again when
  pairing is done and the sync that pulls the family's history is about to start
  (`SyncEngine.onPairingDrainStarting`, after any run that pairing cancelled has finished, so
  that run's end cannot open it), and opens when that sync's run has finished.
- **Taking back** (`DownloadManager.reconcileAutomatic`): stories the automatic downloader queued
  are marked as its own (saved in `pending.json`); the user's are not, and asking for a story the
  automatic downloader queued (a tap on it, "Download everything") makes it the user's. Every run
  first drops the automatic stories that are queued, or remembered after a failure or a relaunch,
  and are no longer in the plan (the place moved, the window shrank). When the switch goes off,
  Low Power Mode is on or there is not enough room, every automatic story goes at once, a running
  one is cancelled too (it is fetched again when allowed). A running one that merely left the
  window is left to finish. Nothing taken back is marked removed, and a request of the user's
  that is still waiting its turn is not lost to it. The resumer leaves automatic records to the
  automatic downloader. **The user's request always wins**: if the user asked for a story (a tap,
  "Download everything") and it failed, an automatic request for it later does not take it over;
  it stays the user's, is retried by the resumer, and is never taken back.
- **Switch** "Keep the next stories ready" (default on) and the number of stories are in Family →
  Downloads, behind the grown-up check. Off: nothing starts, files stay.
- **Holds off** (and says why in Downloads): Low Power Mode ("Paused while Low Power Mode is
  on"); less than 1 GB or 10% of the disk would be left after what is still to fetch, whichever
  is more ("Not enough free space"; an unreadable disk counts as not enough). Free space is what
  the system gives for background work (`volumeAvailableCapacityForOpportunisticUsage`). Stories on
  the device are not counted; everything the automatic downloads still have to fetch is, queued
  and what is left of running ones (`automaticBytesRemaining`).
- **Connection**: the manager's. With "Use mobile data" off nothing starts unless on Wi-Fi;
  stories wait queued and start when Wi-Fi arrives. Automatic downloads also respect Low Data Mode
  (`allowsConstrainedNetworkAccess` is off for them, and they do not start while the path is
  constrained: they would only hold both slots at 0%, ahead of "Download everything"); a story
  the user asked for does not wait for it.
- **Removed stories and collections**: the automatic request (`downloadAutomatically`) never
  clears a story's removal mark, and skips marked stories. A collection the user removed stays
  removed (nothing else of it is fetched), but a story of it inside a listener's window is
  fetched: a story you are about to hear wins. Playing a story in a removed collection no longer
  clears its mark.
- **Failures** follow `shouldRetry` (`single-downloads.md`): network and HTTP errors are retried
  on every run, a bad checksum only after the catalog's sha changes, a storage failure after a
  relaunch or once free space has grown by the story's size.
- Downloads taken back or never started leave no trace: no removal mark, so they can be asked
  for again by the next run.
- The app no longer finishes partly downloaded collections (`DownloadResumer(resumesCollections:
  false)`): a partly downloaded collection is what the window leaves behind. Interrupted and
  failed stories are still finished (`resumePending`). `ensureCollection` and
  `prefetchUnlessRemoved` are no longer called by playback.
- A key change while the resumer is running queues one more run after it.

## On a device

1. **Next three.** Fresh install, pair with a family whose profile is at story 5, Wi-Fi. Without
   opening Downloads, wait a minute: Family → Downloads shows stories 5 to 7 (the collection row
   counts them) and storage grows by three stories.
2. **Follows the place.** On another device move that profile to story 6, wait for this one to
   sync (open it): story 8 downloads.
3. **Story ends.** Play story 5 to the end on this device: the story after the window comes down
   while story 6 plays.
4. **Mobile data.** Turn "Use mobile data" off, Wi-Fi off, move a profile on: nothing downloads and
   no mobile data is used (Settings → Mobile Data). Wi-Fi on: it starts. Turn "Use mobile data" on
   while on mobile data with a download running: it starts again over mobile data at once; turn it
   off while one runs: it stops and waits for Wi-Fi. This also holds for a download that kept
   running from before a force-quit: it is stopped and fetched again under the new setting at
   once (no relaunch, no wait for the next time the app comes to the front).
4b. **Taken back.** With Wi-Fi off and "Use mobile data" off, let stories queue (move a profile
   on), then switch "Keep the next stories ready" off, or turn on Low Power Mode, and turn Wi-Fi
   on: nothing downloads. Moving a profile on several stories while offline leaves only the new
   window queued, not the old one as well.
4c. **Low Data Mode.** Turn it on (Settings → Wi-Fi → the network → Low Data Mode): the next
   stories wait, and none sits at 0%; "Download everything" still downloads. Turn it off: they
   start.
4d. **A failed download stays yours.** Wi-Fi off, tap "Download everything" (or a story) so it
   fails or waits, with a story that is also in a listener's window; switch "Keep the next
   stories ready" off, or turn on Low Power Mode, then Wi-Fi on: your story still downloads.
5. **Low Power Mode.** Turn it on with something missing: nothing starts, and Downloads says
   "Paused while Low Power Mode is on". Turn it off: it starts.
6. **Space.** Fill the device until less than 1 GB (or 10%) would be left: nothing starts and
   Downloads says "Not enough free space". Free some space and open the app: it starts. A story
   that failed for lack of room is tried again once that much room has been freed.
7. **Switch off.** Turn the switch off: nothing new starts; files already there stay. Turn it on:
   the window downloads.
8. **Removed.** Remove one story (a removal screen is #74; until then use the debug build) and a
   whole collection with Remove: neither comes back by itself, except stories of a removed collection
   that a listener is now on or next to.
9. **Fully downloaded.** After "Download everything", opening and closing the app starts nothing
   and deletes nothing.
10. **Grown-up check.** The switch and the number are greyed out until the Family tab is unlocked.

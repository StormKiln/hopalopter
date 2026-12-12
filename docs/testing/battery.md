# Battery: background playback and casting (manual device checks)

Issue #116. A story playing in the background should cost about what any well-behaved audio app
costs, and nothing should run in the background when nothing plays. The simulator can count the
app's own work (see "What the app does per minute" below), but only a real device can say what
that work costs in energy, and only a device can cast. These checks need a device with the build
under test (TestFlight, or a Debug build run from Xcode for the Instruments check).

## What the app does per minute

While a story plays (on the device or on a speaker) the app should do no more than this. Measured
on the simulator for #116 with two listeners and the app in the background:

| Work | Before #116 | After |
|---|---|---|
| Player ticks (AVPlayer periodic observer; Cast position poll) | 60 | 12 by design (every 5 s; every 1 s on a bedtime run’s last story, for the fade; not re-measured) |
| Place saves (`PlaybackRecorder`) | 12 | 3 |
| SQLite transactions (SwiftData saves) | ~48 | 6 |
| Sync requests (network) | 2 | 0.2 (every 5 minutes) |
| Sync timer wakeups | 12 | 0.2 |
| Now Playing info published | ~11 | 1 |
| SwiftUI bodies re-evaluated (Continue card, mini player, scrubber) | 180 | 6 |
| Firefly frames drawn (Now Playing left open, phone locked) | ~3,600 | 0 |

With the app in front and Now Playing open, the fireflies draw 30 frames a second (they drew at
the display's rate before).

A place is saved every 20 s of wall-clock time while playing, and at once on pause, seek, stop,
the end of a story and the app leaving the screen: killing the app mid-play loses at most about
20 s of wall-clock time. A story starting from nothing syncs at once, so the family's other
devices show the new Continue story.

While a story is paused, stopped or finished, or after the sleep timer has stopped it: no ticks,
no saves, no syncs, no timers. iOS suspends the app.

## 1. Settings → Battery after a night (any user, no Mac needed)

1. Charge the phone to 100% in the evening and leave Low Power Mode off.
2. Play a bedtime run as usual (Start bedtime, two or three stories), once on the phone with the
   screen locked, and on another night cast to the speaker and lock the phone.
3. In the morning open Settings → Battery, choose "Last 24 Hours" and tap Magic Woods (or "Show
   Activity").
4. Expected: Magic Woods shows about as much background time as the stories lasted (playing on the
   phone), with a share of the battery like a podcast or music app for the same listening (a few
   percent an hour of playback with the screen off). Casting with the phone locked should show
   little or no background time: nothing plays on the phone.
5. Not expected: a share far above other audio apps, or background time much longer than the
   stories (something kept running after they ended).

## 2. Xcode Organizer: energy reports (TestFlight and App Store builds)

1. In Xcode, Window → Organizer → Reports → Energy (and Battery Usage), choose Magic Woods and the
   build.
2. The reports come from devices that share analytics, a day or more after use. Compare the
   build with #116 against build 31: the background audio and the CPU share should drop, and no
   report should show the app's main thread busy in the background (the fireflies' Canvas or
   SwiftUI layout would show there).

## 3. Instruments on the device (developer)

Needs a Mac with Xcode and the device connected (a Debug or Release build run from Xcode; a
TestFlight build can't be profiled).

1. Xcode → Product → Profile (⌘I), then choose the **Power Profiler** template (Xcode 15 or
   later; on older Xcode, **Energy Log**). Target the device and Magic Woods.
2. Record. In the app choose two listeners and play a story on the phone. Open Now Playing.
3. Lock the phone and leave it for 5 minutes. Unlock, pause the story, lock it again and leave it
   for 5 more minutes. Stop recording.
4. Expected while locked and playing:
   - **CPU**: near idle between short spikes. A spike every 20 s (place save) and one every
     5 minutes (sync) is right; a busy main thread every frame or every second is not.
   - **Network**: one short burst every 5 minutes at most (the sync). Streaming a story that isn't
     downloaded shows the audio's own downloads as well.
   - **Display / GPU**: nothing from the app (the fireflies stop when the app isn't in front).
5. Expected while locked and paused: no activity from the app at all after a few seconds (iOS
   suspends it).
6. To see where time goes, add the **Time Profiler** and **os_signpost** instruments, or use the
   **Activity Monitor** instrument for wakeups: anything regular under `MagicWoodsPlayer` in the
   background that isn't the save every 20 s or the sync every 5 minutes is a regression.

### Casting

1. Repeat the recording above while casting to a speaker: start a story, cast it, lock the phone.
2. Expected: once the phone is locked, little or nothing runs. Nothing plays on the phone, so iOS
   may suspend the app (the Cast session then resumes when it is opened again). If the app does
   keep running while casting (the Cast SDK's session is kept in the background,
   `suspendSessionsWhenBackgrounded = NO`), it should show only the work in the table above: the
   speaker's position is read every 5 s and saved every 20 s; there must be no Cast
   discovery traffic (the SDK stops discovery in the background) and no reconnect attempts while
   the speaker is reachable.
3. After the speaker finishes the bedtime run, the app must do nothing more.

## 4. Simulator counts (developer)

To repeat the per-minute counts: add temporary `os_log` lines (subsystem of your choice) where the
app saves a place (`PlaybackRecorder.save`), saves SwiftData (`modelContext.save()`), requests a
sync (`SyncEngine.requestSync`), publishes Now Playing (`NowPlayingController.publish`) and in the
bodies of the views that show progress; build for an iOS 27 simulator, play a story, send the app
to the background (open Settings), and count with
`xcrun simctl spawn booted log stream --predicate 'subsystem == "<yours>"'`. The UI-test fixture's
stories are 30 s long; lengthen them locally (`-t` in `scripts/make-uitestcontent.sh`) so story
changes don't add save points to the count. Remove the logging before committing.

Unit tests hold the main numbers: `PlaybackBatteryTests` (MWPKit: a minute in the background costs
three place writes, at most one Now Playing publish and two position updates),
`PlaybackRecorderTests.savesAPlaceEvery20SecondsOfTicks` (MWPCore) and
`SyncTriggerPolicyTests` (a playing sync every 5 minutes, none while offline).

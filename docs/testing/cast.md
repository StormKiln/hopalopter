# Google Cast: manual device test

CI can't test Cast: the simulator finds no receivers. `CastSessionModel` (MWPKit) has unit tests
for the session lifecycle and the receiver queue. The SDK adapters in `App/Sources/Cast/` need
this manual run on real hardware before each release that touches Cast or playback.

## You need

- An iPhone with a build of this branch (Debug or TestFlight), paired with a family whose CDN is
  deployed with the Cast CORS headers (plan 5, Task 4).
- A Chromecast, Google TV or Nest speaker on the same Wi-Fi. The app uses the Default Media
  Receiver (`CC1AD845`), so the device needs no registration.
- At least two stories in one collection, and one listener selected.

## Steps and expected results

1. **Local network permission.** Open Now Playing and tap **Cast**. The tile is a real button:
   it starts device discovery and opens the SDK's chooser ("Cast to"), so iOS asks for local
   network access ("Find speakers and TVs on your Wi-Fi so stories can play on them."). Allow
   it. The chooser then lists the speaker. (The SDK's own first-tap explainer is skipped: the
   tile calls `presentCastDialog` itself, not the SDK's button.) Check it on a network with no
   speaker too: the chooser must still open (the UI test only sees it open; what it says without
   devices is the SDK's).
   Tap **AirPlay** too: the system route picker opens (it cannot be seen on the Simulator).
2. **Hand over mid-story.** Play a story on the phone for about a minute. Tap Cast and pick the
   speaker. The story carries on from the same place on the speaker, and the phone goes quiet.
   Under the title, Now Playing shows "Playing on <device>", and the Cast tile is filled in. The
   lock screen and other apps' audio aren't held by this app (its audio session is inactive).
   Then repeat with the story **paused** on the phone: cast to the speaker. The speaker stays
   paused at the same place (it must not start playing by itself), and Play on the phone starts
   it.
3. **Controls.** On the phone, pause, play, skip ±15 s and scrub. The speaker follows each one
   within about a second, and the phone's position tracks the speaker's.
4. **Key rotation (optional; needs admin access).** Rotate the family's audio key and run a sync
   on the phone (pull to refresh, or Family → Sync now). The story reloads on the speaker at the
   same place, still playing.
5. **End of a story.** Seek to the last 10 s and let it finish. The next story starts on the
   speaker at 0:00. After the next sync, the finished story shows one listen for each listener,
   with no duplicates.
6. **Drop the session.** While it's playing on the speaker, turn off the phone's Wi-Fi for
   about 10 s, then turn it back on. While it's off, Now Playing shows "Reconnecting to …" and
   nothing else changes. When the session resumes, the phone picks up the speaker's position
   and keeps going without a reload or a jump. Then unplug the speaker. Once the SDK gives the
   session up, the phone shows the story paused at about the place where it dropped, and the
   Cast line is gone. Tap Play: it resumes on the phone from that place.
7. **Stop casting from the phone.** Cast again and play. Under "Playing on <device>", tap
   **Stop casting**: the speaker goes quiet within a few seconds (its screen, if it has one, leaves
   the story), and the phone shows the story paused at the speaker's place. Play resumes it on the
   phone. Repeat with Cast → Stop casting (while casting, the Cast tile opens the app's own sheet,
   not the SDK's dialog): the same.
   **7a. Move to another speaker. Needs two Cast speakers or TVs on the Wi-Fi.** Cast to speaker A
   and play for a minute. Tap Cast: the sheet says "Playing on A" and lists B under "Move the
   story to". Tap B. Within about ten seconds: A goes quiet, B plays the same story from about the
   same place (a few seconds back at most), and Now Playing says "Playing on B" with Pause showing.
   Pause and Play on the phone act on B. Repeat with the story paused on A: it moves to B paused,
   and Play starts it there. Then switch B off at the wall and move to it from A: A stops, the
   phone shows the story paused here, never playing on the phone, and a banner says "Couldn't
   start B; the story is paused here." (VoiceOver reads it out). The app tries B once more about
   a quarter of a second after A's session ends before it gives up, so a speaker that is only
   slow to accept still gets the story.
   (The SDK's own dialog does nothing when another speaker is picked while casting: its
   `startSessionWithDevice:` refuses while a session exists. That was the bug: "it kept playing
   on the original device".)
8. **Lock the phone while casting. Required before every TestFlight build.** The Default Media
   Receiver has no queue of its own, so the app loads the story and the stories after it
   (at most 50, crossing seasons and on into the next collection) as a Cast queue. This step
   proves the speaker goes on by itself while the app is suspended. Use a collection with at
   least three stories. (To check the next collection too, start from its last story: the
   speaker should go on into the first story of the next collection.)
   1. Cast, play story 1 and seek to its last 30 s. Lock the phone and leave it locked for at
      least five minutes, so story 1 ends and story 2 plays on, and ideally story 3 starts too.
   2. While it is locked, listen to the speaker (don't touch the phone):
      - Story 2 starts on its own within a few seconds of story 1 ending, and so on after it.
        **If the speaker goes quiet at the end of story 1, the queue is missing: this blocks
        the build.**
   3. Unlock the phone and open Now Playing:
      - It shows "Playing on …" with the story and position the speaker is at now, not story 1.
        Nothing restarts on the speaker, and the position doesn't jump back.
      - After the next sync, every story that finished on the speaker while the phone was locked
        has exactly one listen for each selected listener, and the story playing now has none.
        **A story with two listens, or none, blocks the build.**
      - The saved place of the story playing now is the speaker's place (Home → Continue).
      - If the session was suspended and then resumed, the phone adopted the speaker's story
        and place rather than reloading or jumping back.
      - **3b.** If the session was suspended and resumed while the phone was locked, let one more
        story end on the speaker now, with the phone unlocked. The phone follows to the next
        story on its own, and after the next sync the story that just ended has exactly one
        listen per listener. (This proves the resumed session still tracks the speaker's
        queue.)
   4. While it plays, tap Next on the phone. The next story starts at 0:00 on the speaker and
      the story after it follows on its own at its end.
   5. At the end of a story, tap Cast → Stop casting within a few seconds. The speaker doesn't
      start the next story after the session is gone, and the phone shows the next story
      paused at 0:00, not playing. (Hard to time; try two or three times. A phone that starts
      playing the next story here, or a speaker that goes on, fails.)
   6. **Sleep timer.** The speaker keeps its queue with the phone locked, so the timer has to
      stop it there. Cast, then set **End of story**, near the end of story 1, and lock the
      phone: the speaker finishes story 1 and stops. Story 2 must not play: the phone shows
      story 2 paused at 0:00 (the speaker is given story 2 paused). Then, with the phone
      unlocked: set **End of story** near the end of a story and watch Now Playing as it ends.
      Whenever the speaker is playing, the phone shows Pause; when it has stopped, Play. Tap
      Play: story 2 plays on the speaker from 0:00 (the story that ended does not start over),
      and Pause pauses it. The lock screen and CarPlay show the same state. Repeat with
      **15 minutes**: the
      speaker stops at the end of the story it is on, even if the 15 minutes aren't up (a
      timer with minutes sends nothing after the current story, since the phone's own timer
      can't be relied on while it is locked), and the next story doesn't start. Last, set **End of story** while casting with the phone unlocked,
      then switch the timer off again: the speaker carries on through the stories after the
      current one (it may re-buffer for a moment when the timer changes).
      **A speaker that plays on past the timer blocks the build.**
      **After 2 stories.** Cast story 1, set **After 2 stories** near its end (the tile shows
      "Story 1 of 2"), and lock the phone. Story 2 starts on the speaker by itself and plays to
      its end, then the speaker stops: story 3 must not play (the phone shows story 3 paused at
      0:00 once unlocked, the timer is off, and stories 1 and 2 have one listen each). Repeat
      with the phone unlocked: the tile moves to "Story 2 of 2" when story 2 starts, and
      Play afterwards plays story 3 on the speaker. See also [bedtime.md](bedtime.md).
      **A speaker that plays on past story 2 blocks the build.**
   7. **Mid-story lock.** Cast, play story 1 and lock the phone at about 50% of it (not near
      the end, so the phone never ticks past 90%). Leave it locked until the speaker is two
      stories on (story 3 playing), then unlock. Stories 1 and 2 each have exactly one listen
      per listener after the next sync and story 3 has none; Now Playing shows story 3 at the
      speaker's place. **Story 1 with no listen, or any story with two, blocks the build.**
   Record the result. A failure here blocks the build.
8a. **Skip after a long lock (#101). Required before every TestFlight build.** Cast, play a story
   and lock the phone for **10 minutes or more** (long enough for iOS to suspend the app and
   drop its connection to the speaker). Wake the phone, open Magic Woods and, without waiting,
   tap Next twice.
   - The speaker follows: the first Next moves it one story on from the story it is on now, and
     the second one more, each from 0:00, and the phone stays quiet the whole time. (If it went
     on by itself during the lock, Next goes on from there.) Now Playing says "Playing on <device>" (or "Reconnecting to <device>…" for a
     moment first) and the Cast tile is filled in. A story that starts on the phone while the
     speaker plays on **blocks the build**. If the app can't tell that the speaker still has our
     queue (no answer within 8 s, or a status it can't read), Next asks: "Reconnect to <device>",
     "Play on this phone" or "Not now", and the story asked for plays where you say. Note which
     of the two you got.
   - The first Next may take a few seconds (it waits up to 8 s for the session to come back or
     be joined again, or for discovery to answer): the Play button shows a spinner and Now Playing says "Reconnecting to
     <device>…" meanwhile. Pressing Next several times skips once. Pause cancels the wait.
     Nothing else in the app freezes.
   - The speaker follows to where it is, not to where the phone was: if it went on to story 3
     during the lock, the phone shows story 3 (not story 1 again), and the stories that ended
     on the speaker have one listen each after the next sync. With an **N stories** timer set
     before the lock, the stop is still at the Nth story, unless the speaker had already stopped
     at it during the lock: then the run is over (the timer is off) and the stale story is not
     loaded onto the speaker again. Pause while "Reconnecting" shows: the speaker ends up
     paused, not playing.
   - In Console (subsystems `MagicWoods` and `MWPKit`, category `cast`), note the lines
     "session suspended, reason N", "session ended with an error: domain … code N" and
     "session ended: … lost true/false". They say which path the SDK took.
   - Repeat with the speaker's power cut during the lock, and switch it back on after waking:
     the app says "Couldn't reach <device>. It may still be playing." or, with a "Reconnect to
     <device>" button, "Lost connection to <device>." (the app joins a lost speaker again by
     itself only when it is sure what runs there is ours, see 8c), tapping Next asks before anything plays on
     the phone, and the Cast tile is not filled in. Note which outcome you got and how long the
     wake took.
   - Repeat once with the app force-quit during the lock: after relaunch, tap a story at once.
     It must not play on the phone and then jump: it waits for the resumed session, then plays
     on the speaker, also within the first few seconds of the launch, before "Reconnecting" ever
     shows. (If the SDK finds no session to resume, it plays on the phone after about 5 s.) With
     an N-stories timer set before the kill, the run must still be there afterwards (unless
     the speaker had already stopped at its stop).
   - A night's lock: lock the phone for more than 10 minutes with the speaker playing and wake
     it: the time away makes no difference (8c). The app shows the speaker still casting where it
     is; a speaker that stopped, or runs someone else's media, has the story here, paused, and a
     notice, and the speaker is not touched.
   - Not a loss: while casting, stop the speaker from another phone or the Google Home app, or
     cast something else to it, then unlock: Now Playing says "<device> stopped. The story is paused
     here." (or "<device> is playing something else. The story is paused here." while someone
     else's media plays there, and the other phone's media keeps playing). Tap Next: the story
     plays on the phone and nothing is cast to the speaker. A night later (the speaker idle),
     "<device> stopped."
8b. **Device A/B: `suspendSessionsWhenBackgrounded` (not changed by #101).** The app sets it to
   NO (`CastController.setUpContext`), which the SDK documents as right only for an app that
   can hold network connections in the background. This app can't while casting (its audio
   session is inactive), so iOS suspends it and the connection to the speaker is dropped
   without the SDK being told: that is how a long lock ends in a lost session. History: the
   setting arrived in the initial commit with the comment "keep the session while the app is in
   the background (the speaker keeps playing)"; no later commit or doc gives a reason, and
   nothing tests it. Compare YES against NO on one device, one speaker, with the Debug build
   (change the line, rebuild; do not ship the change without this run):
   1. For each of YES and NO: cast, play, lock for 10+ minutes, wake, tap Next twice. Note how
      long until the speaker follows, whether "Reconnecting to <device>…" showed, whether the
      notice "Lost connection to <device>." showed, and the Console lines of step 8a.
   2. For each: cast, play, switch to another app for 30 s and back. The speaker never stops or
      restarts, the position doesn't jump, and the phone shows "Playing on <device>" again
      within a few seconds.
   3. For YES, with the phone locked and the story playing on the speaker: the lock screen's
      pause, play, next and previous and the scrubber all act on the speaker (the SDK suspends
      its connection when the app goes to the background, so they may only work after a
      reconnect: note the delay). Repeat with CarPlay connected (the car's Now Playing and its
      Next button): story changes reach the speaker. If either only works with NO, YES stays
      out.
   4. For each: the volume buttons and the speaker's volume popup after a wake.
   Record which setting loses the session less often and which keeps lock-screen and CarPlay
   control working; change the setting only if YES is better on both.
8c. **Wake shows that it is still casting, and where (#149). Required before every TestFlight build.**
   Like any media app: switching back to Magic Woods shows the speaker still playing, whatever
   the time away. Run each case with a story playing on the speaker.
   1. **Short lock.** Cast, play, lock the phone for 30 seconds, wake it and open the app. Within
      a second or two Now Playing, the mini player, the lock screen and CarPlay show **Pause**,
      "Playing on <device>" and the speaker's place. Nothing reloads on the speaker and the place
      doesn't jump back.
   2. **Long lock.** Repeat with the phone locked for **20 minutes or more** (and once with the
      app swiped to the background instead of locked). The result is the same: still "Playing on
      <device>" with the speaker's place, Pause showing. For a moment it may say "Reconnecting to
      <device>…" (the SDK resuming, or the app joining the speaker again); it must never show Play
      over a speaker that is playing our story.
   3. **Controls after the wake.** Tap Pause: the speaker pauses. Tap Play: it plays again. Skip
      15 s: the speaker follows.
   4. **Speaker changed while away.** Pause the speaker from its own controls (or another phone)
      during the lock, wake the phone: the phone shows **Play**, at the speaker's place; Play plays
      it there with no new load. Repeat with the speaker paused before the lock and played from its
      own controls during it: the phone shows Pause.
   5. **Speaker no longer ours: it must not be touched.** The Cast SDK stops the receiver when
      the phone is its **only** sender and its session ends (`GCKSessionManager.h`), so the app
      never ends a session whose media isn't ours and never starts one on its own over another
      application. Run each with the speaker playing our story before the lock:
      a. (Move and Stop on a speaker we left.) While the Cast line says "Connected to
         <device>" with **Disconnect**, the Cast sheet offers no "Move the story to", and
         Disconnect leaves the session without asking the receiver to stop (the other phone's
         media keeps playing when it has a session; if this phone was the only sender the SDK
         stops the receiver on its own, note which happened). No volume slider shows for it.
      a2. During the lock, cast something else to the speaker from another phone, then wake the
         phone: the story is here, paused, Now Playing says "<device> is playing something else.
         The story is paused here." (or "<device> stopped. The story is paused here." when the
         speaker was stopped). The other phone's media keeps playing: it is not paused,
         stopped, replaced or loaded over, and the Cast line says "Connected to <device>" with
         **Disconnect** (a tap leaves the session; the other media may still stop if this phone
         was the only sender, note it).
      b. During the lock, **start YouTube or Spotify on the speaker** (it runs another
         application now), wake the phone: the app must **not** start a session or launch our
         receiver over it. The phone shows "Lost connection to
         <device>." with **Reconnect to <device>** and **Play on this phone**. Tapping Play, Next
         or a story asks the same two things (an alert); nothing plays, on the phone or the
         speaker, before the answer (check the Console: no "joining the lost speaker"). Answer
         "Not now": nothing plays. Answer "Play on this phone": what was tapped plays there. The offer's
         tap asks "Cast the story to <device>? This replaces what's playing
         there." and only then starts a session. Play, Next and the lock screen's controls **never
         start a session** on a speaker that isn't known to be ours, and **never play on the
         phone by themselves**. **A speaker whose YouTube or Spotify playback is stopped or replaced without
         that question blocks the build.**
      c. With "Hey Google, stop" during the lock: "<device> stopped. The story is paused here."
         and no Reconnect button.
      d. With the speaker's power cut and back on: "Couldn't reach <device>. It may still be
         playing." with the Reconnect button if it can't be found again within a few seconds.
      Never silent: a notice always says why.
   6. **Joined on its own only when it is ours.** Lock for 20 minutes with our story playing and
      nothing else touching the speaker: on waking the app may join it again by itself (Console:
      "joining the lost speaker: discovery sees our application on it") and shows "Playing on
      <device>". If the Console instead says "not joining it, offering to reconnect", the
      "Reconnect to <device>" button is shown and a tap does the same join. Note which happened,
      and whether the speaker's status text (not logged) was the same as before the lock.
   7. **Reconnect after a slow status.** Wake with the phone's Wi-Fi coming back slowly: the
      phone may say "Reconnecting to <device>…" for up to about 15 seconds. If the speaker never
      answers, the story is here, paused, "Couldn't hear from <device>. The story is paused
      here." with Reconnect, and the speaker is not paused, loaded or ended. Tap Reconnect: the
      phone follows the speaker again.
   8. In Console (subsystems `MagicWoods` and `MWPKit`, category `cast`) note which path ran:
      "session suspended" / "session ended: … lost true/false", "joining the lost speaker:
      <why>", "not joining it, offering to reconnect", "resumed: following the speaker's own
      queue" or "speaker not followed: <reason>; ending its session: true/false". Record them with
      the result: they tell which way the SDK went after the lock.
   8b. **Status text.** Cast, and change story three times (Next from the phone, then from the
      lock screen, then let one end on its own). The app takes a
      text for ours when it is the one recorded while we cast, or the same text with the title of
      a later story of the queue in it. After each change record the speaker's status text from the `cast` Console lines ("status text known", and the text in a debugger
      watch of `GCKDevice.statusText`; never write a name down). If it changes with
      the story but doesn't contain its title, the automatic join never fires after a story change
      (every wake is a question): note what it contains instead. Note also what it reads when
      YouTube or Spotify runs there.
   8c. **L1: a command from the background.** With the app in the background (the phone
      locked), after a loss, press Play or Next on the lock screen: within about 8 s
      the speaker follows (if discovery sees our queue on it) or nothing happens, and the notice
      and its two buttons are there when the app is opened. **The story starting on the phone
      blocks the build.** With CarPlay connected and the speaker out of reach, Play on the car's
      screen plays in the car after about 8 s.
   8d. **A dead connection.** Cast, lock for 20 minutes, wake: if the SDK still says connected
      but the speaker doesn't answer within 3 s, the phone says "Reconnecting to <device>…"
      (Console: "did not answer after the wake: reconnecting") and then follows the speaker.
      Within about 15 s of the wake it either follows it or says "Couldn't reach <device>. It may
      still be playing." with the two buttons. It never stays on "Reconnecting".
   9. **Stop while rejoining.** Wake after a loss and tap Stop casting while "Reconnecting"
      shows. When it lands on our queue the speaker stops; when it lands on someone else's
      media it is left without stopping that media (Console: "leaving it without stopping").
   9b. **A confirmed Reconnect onto an empty speaker.** Wake after a loss, cast nothing else, but
      let the speaker go idle (stop it from its own controls), tap "Reconnect to <device>" and
      answer Cast: the story is **loaded on the speaker** at the place it was here, paused as it
      was. Repeat with the speaker still playing our queue (it is followed, nothing loaded) and
      with another sender's story playing (it is left alone).
   10. **Relaunch onto someone else's story.** Cast, force-quit, then play the same story from
      another phone to the speaker and reopen: the app must not take it over or load over it
      (Console: "the speaker plays media that isn't the queue this app sent"). A relaunch onto
      our own queue adopts it as before (its tag is kept with the resume marker when the app goes
      to the background or the session connects; a queue loaded while backgrounded after that
      is not adopted: note it if it ever happens). A speaker still holding a queue from an older
      build (no tag) is not adopted at the first relaunch after this update, once; the next
      story the user plays carries a tag.
   11. **No prompt at launch.** On a fresh install, the Local Network prompt appears only when
      the Cast button is first used, not at launch.
   **Unknown without a device (each failure blocks the build, or turns the automatic join
   off):** whether discovery reports the speaker again after a wake (`didInsertDevice` /
   `didUpdateDevice`, after the app's rescan) so an automatic join ever happens; whether the
   speaker's status text while our application runs is stable across story changes (it decides
   how often the join is automatic rather than a tap); whether starting a session with a speaker
   whose receiver application is still running joins it without relaunching
   (`relaunchIfRunning` is off); whether a session left connected on a speaker whose media isn't
   ours stays healthy; and what the receiver does when this phone is the only sender and the
   user taps Disconnect.
9. **Relaunch while casting.** Cast with a listener selected, then force-quit the app while a
   story plays on the speaker, and reopen it. The SDK resumes the session. Within a few
   seconds Now Playing shows "Playing on …" with the story the speaker is on (not an empty
   player) at about the speaker's place, still playing; the speaker may re-buffer briefly, but
   it must not switch story or jump to another place. The listeners are the ones selected.
   Repeat with the story paused on the speaker: the app adopts it paused. Repeat with nobody
   selected: the app adopts nothing and the speaker keeps playing. Then choose another story:
   it plays on the speaker, with its queue.
   **Stop after a relaunch.** Force-quit while casting (the speaker keeps playing: that is how
   Cast works, Spotify does the same), reopen, wait for "Playing on …" with Pause showing, then
   tap Pause: the speaker pauses. Tap Play, then **Stop casting**: the speaker stops and the
   phone shows the story paused. Also relaunch after an **End of story** stop (the speaker
   paused on the next story): the phone shows that story paused, and Play plays it on the
   speaker without starting anything over.
   **Foreign sender.** While the phone is suspended or the app is closed, cast a different
   story from a second phone (or another app) to the same speaker, then bring the first app
   back. It must not take over the second sender's story: it doesn't adopt it, credits no
   listens for it, and leaves it playing: the story is here, paused, with a notice; it never
   follows the foreign queue and never loads over it.
   **Relaunch mid-run.** Cast with **After 2 stories**, let the speaker go on to story 2 (the tile
   reads "Story 2 of 2"), force-quit the app and reopen it. Now Playing shows "Playing on …" with
   story 2 playing at the speaker's place and the tile "Story 2 of 2" (the timer was Off until
   the session resumed). The speaker doesn't
   re-buffer, switch story or jump (the app took over the queue it already had). Let story 2
   end with the phone locked: the speaker stops on story 3 paused. A speaker that plays on past
   story 2 after a relaunch blocks the build. Repeat with another phone casting the same stories
   to the speaker while this app is closed: this app must leave that queue alone (adopts
   nothing, loads nothing over it, the saved run is forgotten).
   **Relaunch mid-list, no timer.** Cast a list (step 13) with the timer Off, force-quit the
   app and reopen it: the list comes back the same way a bedtime run does (see "Relaunch
   mid-list" in step 13). A list needs no timer to be kept; End of story is kept with it, a
   15-minute timer is not.
   **Catch-up after an After 2 stories stop.** Cast story 1 near its end with the timer on
   **After 2 stories**, lock the phone and let the speaker play story 2 and stop paused on
   story 3. Unlock and open Now Playing: it shows story 3 paused at 0:00, the timer off, and one
   listen each for stories 1 and 2. Then repeat with **After 3 stories** and unlock while story 2
   is still playing: Now Playing shows story 2 playing at the speaker's place, the tile shows
   "Story 2 of 3", and the speaker doesn't pause, reload or jump back. It still stops after
   story 3.
   **Catch-up after an End of story stop.** Cast story 1 near its end with the sleep timer on
   **End of story**, lock the phone, and let the speaker stop on story 2. Still without the
   phone, start story 2 from the speaker's own controls (or the Google Home app) and let it play
   a minute. Unlock and open Now Playing: it shows story 2 playing at the speaker's place with
   Pause showing and the timer off. The speaker doesn't pause, reload or jump back to 0:00.
   **Drop during a load.** Start a story on the speaker and turn the phone's Wi-Fi off within a
   second of tapping it (before it starts). Turn it back on within 10 s: once the session
   resumes the story plays (or sits paused) on the speaker; the phone doesn't show "Couldn't
   play on the speaker." for the dropped load.
10. **Speaker can't fetch the story.** Block the CDN for the speaker only (for example, with a
    router rule for the speaker's IP), then cast while a story plays. The phone shows
    "Couldn't play on the speaker.", and the story stops with its place saved. The session stays
    connected. Lift the block and tap Play: the story starts on the speaker from the saved place.
    (A handover that can't even start, because the phone has no content endpoint, ends the
    session and keeps playing on the phone. The unit tests cover that case.)
11. **Pairing guard.** Start pairing (Family → Connect) and, while it runs, try Play from the
    mini player. Nothing plays until pairing has finished.
12. **Volume buttons and the volume popup.** With the app in front, Cast to the speaker and play.
    The phone's volume buttons only ever change the phone's volume (as in Spotify). While casting,
    a press also brings up a popup with a slider for the speaker's volume.
    - Press the phone's volume up and down. The phone's volume changes (check Control Centre's
      slider) and the system's own volume bar shows as normal. A card appears at the top with a
      speaker (mute) button, a slider and the speaker's level. The speaker's volume does not
      change by itself.
    - Drag the card's slider: the speaker follows within about a second, the thumb stays under the
      finger, and the card stays up while the finger is down. About 3 s after you let go (or after
      the last press or tap on mute), it goes. Pressing a button again, or touching the card,
      starts the 3 s again.
    - Tap the card's mute button: the speaker mutes and the icon changes; tap again to unmute. On
      a speaker that can't be muted the card has no mute button.
    - Touch anywhere outside the card (a story row, a tab, a button): the card goes and the touch
      still works. Check it again after using the keyboard (voice search typing, the search tab)
      and after opening and closing a sheet. Swipe the card up (not on the slider): it goes.
      Touches elsewhere on the screen are never blocked while it is up: scroll the story list
      with the card showing.
    - **Route changes.** Connect AirPods (or a car's Bluetooth) or plug in wired headphones, and
      unplug them, while casting: the card does not appear by itself. Then press a button: it
      does.
    - Open a sheet (the speaker list, a story's description) and press a button: the card shows
      over the sheet.
    - The speaker's own volume changes (from another phone, the Home app or the speaker) move the
      Now Playing slider, and the card's if it is showing, but never bring the card up.
    - Now Playing shows a volume slider under the transport buttons, with a speaker button on the
      left (tap to mute) and a loud icon on the right. Drag it: the speaker follows within about
      a second, the thumb doesn't jump back while the finger is down, and no card shows.
    - VoiceOver: when the card appears, VoiceOver moves onto its slider and says "Speaker volume
      40 percent, adjustable" (once per appearance, not on every press while it is up).
      Swipe up and down changes the volume by one step; the mute button reads "Mute"/"Unmute";
      the two-finger scrub (escape) dismisses the card. While VoiceOver stays on the card it does
      not time out; move VoiceOver away and it goes after 3 s.
    - Dynamic Type at the largest accessibility size: the card's slider takes the full width with
      the mute button and level below it; nothing is clipped, and the slider is still easy to hit.
    - Play another app's music (Spotify) on the phone first, then Cast and press the buttons: the
      other app is neither ducked nor stopped by this app.
    - Lock the phone, or switch to another app: a press shows no card (the app doesn't watch the
      volume then) and the other app's audio isn't stopped. Come back and press: the card shows
      again, with no new Cast tap. Cast → Stop casting: a press shows no card and the slider is
      gone.
    - **Second cast.** Cast, tap Cast → Stop casting, cast again (the same speaker, then
      another), and press the buttons: the card shows, as on the first cast. Repeat after a call
      or Siri while casting, and after unplugging the headphones or the car's Bluetooth. (A watch
      that failed to start after the first cast shows as presses that bring up no card.)
    - A speaker with fixed volume (a TV or soundbar that sets it itself): no slider, and a press
      shows no card.
    - Layout, on the smallest phone you have (an SE if possible) with the largest Dynamic Type
      size too: "Playing on …" and **Stop casting** under the title, the volume slider under the
      transport buttons, all visible or reachable by scrolling, nothing overlapping or clipped.
    Record the speaker model. **Buttons that change the speaker's volume by themselves, no card on
    a press, a card that blocks touches outside it, or a stopped or ducked other app, fail this
    step.**

    **Known limitation.** At the phone's maximum or minimum volume a press changes nothing, so
    iOS reports no change and no card shows (turn the phone's volume to the middle to check the
    card). The app doesn't work around it: the usual trick of nudging the volume back to detect
    the press would change the phone's volume.

    **Outside the app (not supported).** The card only shows while the app is in front. iOS gives
    an app no way to see the volume buttons from the lock screen or the background; a silent
    playback session held for that would make this app the system's Now Playing app, stop other
    apps' audio and cost battery, so it isn't done (see `AudioSessionController.setVolumeWatch`,
    which keeps only a quiet `.ambient` session, and only while the app is in front and casting).

13. **A play list on the speaker.** Start a list with Play favourites (see
    [play-favourites.md](play-favourites.md)) with three or four favourites that are not in
    library order (for example the last story of a collection first, then two from the start),
    either on the phone and then cast it at the first story, or with the speaker already
    connected (the button stays while casting). The speaker plays the list's stories in the list's order, from the first story's saved
    place (0:00 for a story that is new or finished) and then each next one from 0:00, and stops
    after the last; it never goes on into the library. Lock the phone through the first two stories
    and unlock: Now Playing shows the speaker's story, and each story that finished has exactly one
    listen. Set **After 2 stories** while the list plays: the speaker stops on the third story
    paused. Tap Next on the last story of the list: nothing happens. Pick a story outside the
    list on the phone: it plays on the speaker followed by library order.
    **Relaunch mid-list, no timer.** With the timer Off, force-quit the app while the speaker is
    on the list's first story and reopen it. The app adopts the speaker on that story with the
    list's order back: the speaker doesn't re-buffer or switch story, and nothing is sent to it.
    Let it go on by itself, with the phone locked or not: each story that finishes has exactly
    one listen, a story that is next in the library but not in the list gets none, and the
    speaker stops after the list's last story (it never goes on into the library). Also relaunch
    after the list ended and after you chose a story outside the list: the app has no list then
    and puts library order on the speaker. A list is kept for 6 hours; a relaunch later than
    that also puts library order on the speaker (and nothing is credited for the stories of the
    old list); with the speaker on someone else's queue the app leaves it alone.
    **Relaunch mid-list with End of story.** Set **End of story** while the list plays, force-quit
    and reopen the app on the same story. The list is back, the timer reads End of story again,
    and nothing is sent to the speaker (it keeps its queue, stop included). Let the story end
    with the phone locked: the speaker stops on the list's next story, paused, with the timer
    off and one listen for the story that ended. If the speaker stopped while the app was closed,
    the app shows the next story with the timer off (it doesn't stop a second time) and doesn't
    reload the speaker: one that was played again keeps playing without re-buffering. If another
    phone cast to the speaker while the app was closed, the app leaves that queue alone (it
    adopts nothing and loads nothing over it; the run is over). A
    **15-minute timer** is not restored after a relaunch: the list is, and it plays on past where
    the timer would have stopped it.
    **Relaunch mid-list with a timer.** With **After 3 stories** set, force-quit the app while
    the speaker is on the list's first story and reopen it. The app adopts the speaker as above,
    and the tile reads "Story 1 of 3". Each story that finishes has exactly one listen, the
    tile counts the list's stories, and the speaker stops on the item after the third and Now
    Playing shows it paused.
    **A story of the list has left the catalog** (with or without a timer). The list is not
    restored: the app goes on in library order from the story the speaker is on and loads the
    queue again. With **After N stories** it still counts stories by the list's saved order (a
    speaker one list story ahead reads "Story 2 of 3") and puts the stop after the Nth story. No
    story that did not play gets a listen, and the timer is not switched off early.
    See also [play-list.md](play-list.md). **A speaker that plays a story that isn't in the
    list, or the list in another order, a story credited without having played, or a timer that
    stays armed after the speaker stopped, blocks the build.**

Write down the device model, iOS version, receiver model and firmware, and the result of each
step in the release notes or PR.

## Diagnostics runs (#149): the 0a and 0b captures

Why a long lock loses the speaker, or whether the app only reads it wrong, is decided from one
device run, not from the code ([design](../design/cast-background.md), "Instrumentation plan").
Needs a Mac with `idevicesyslog` (`brew install libimobiledevice`), the iPhone plugged in and
trusted, one speaker, and a story with at least two stories after it. **Launch the app from the
Home Screen, not from Xcode**: an attached debugger keeps it from being suspended. Nothing in a
capture file is attached to an issue unfiltered: keep the files on the Mac.

### The two hidden switches (0b)

Both are off by default, which is how the app always behaved. They are read **only when the app
starts**: change them, then swipe the app away and open it again. The `launch` line of a capture
says which ones were on.

| Switch | Off (default) | On |
|---|---|---|
| **Cast SDK log** (`CastDiagSdkLogs`) | The SDK logs nothing (its log can hold media URLs, which carry the audio key, and speaker names) | The SDK's session, socket, heartbeat, resume, suspend and device messages go to `cast-diag gck …` through an allowlist (`CastDiag.allowlisted`): only the SDK's own vocabulary words, integers of up to six digits and error domain constants are kept; every other word shows as `…` |
| **Suspend Cast in background** (`CastDiagSuspendInBackground`) | `suspendSessionsWhenBackgrounded = NO` | `YES`: the SDK is told when the app goes to the background and resumes the session on return |

**On a TestFlight build (no Xcode):** open the iPhone's **Settings app**, scroll down to
**Magic Woods** (in the list of apps), and under **Cast diagnostics (for the owner)** flip
**Cast SDK log** and/or **Suspend Cast in background**. Then force-quit Magic Woods and open it
from the Home Screen. The switches are the app's page in Settings (`Settings.bundle`), not
anything in the app's screens, so a child using the app never sees them. Anyone who has the
phone can see the page in Settings, so turn both off after the run. The page is for internal
TestFlight builds only: it must come out before any App Store build (#156;
`make app-build-release APP_STORE=1` fails while it is in the app).

**From Xcode or the Simulator:** a launch argument sets the same key, for example
`-CastDiagSdkLogs YES -CastDiagSuspendInBackground YES` (scheme arguments, or
`make app-run SIM_ID=<udid> ARGS="-CastDiagSdkLogs YES"`).

### What the lines are

Every line starts with `cast-diag` (subsystem `MagicWoods`, category `cast-diag`, at `notice` so
`idevicesyslog` relays it; the SDK's are category `gck`). A line carries booleans, enums, counts,
seconds, and a speaker only as a short stable hash (`speaker=3fa2c1d0`, the same speaker in every
run). **Never** a URL, key, token, host, speaker, family or listener name.

| Line | When | Main fields |
|---|---|---|
| `launch` | Every launch | `marker` (`yes`: a session was live when the app last went to the background, so the SDK may resume it; `no`: nothing to resume), `app` (active, inactive or background), `sdkSession`, `markerAge` (s), both switches |
| `bg enter` / `fg enter` | Backgrounded (`didEnterBackground`) / back in front (`willEnterForeground`) | `model`, `connectionState` (0 disconnected, 1 connecting, 2 connected, 3 disconnecting), `sessionConnected`, `remoteClient` (media client connected), `player` and `statusAge` (the cached media status's state, and seconds since the last status), `discovery`, `devices`, `speaker`, `speakerListed`, `audioActive`, `volumeWatch`, `audioCategory`, `bgRemaining` (bg only), `away` (s, fg only) |
| `bg tick n=N` | Every 10 s while backgrounded; stops in the foreground | `bgRemaining`. The last tick before a gap dates the suspension from inside the app |
| `fg snapshot +1s`, `+3s`, `+10s`, `+30s`, `+60s` | After `fg enter` | The `fg enter` fields, plus `shows=pause` or `play` (what the play button shows) |
| `sdk <callback>` | Every session manager callback: `willStart`, `didStart`, `didFailToStart`, `willResume`, `didResume`, `willEnd`, `didEnd`, `didSuspend`, `didUpdateDevice`, `didReceiveDeviceStatus`, `didReceiveDeviceVolume` | `speaker`; `reason=` (suspend) or `errDomain` / `errCode` (and `underDomain` / `underCode`) for errors, including `didFailToStart` |
| `discovery didInsert`, `didUpdate`, `didUpdateAndMove`, `didRemove` | Discovery listener callbacks | `speaker`, `idle`, `busy`, `textKnown` |
| `status` | Every media status | `player`, `idle` (reason), `nonce=yes` (the status is our queue), `item` (index in the queue) `of` (queue length), `mediaSession` |
| `request` | A load request's end | `result` (complete, failed, aborted), error domain and code |
| `remote command` | A lock-screen, Control Center, headphone or CarPlay command arrives | `command` (play, pause, nextTrack, ...), `app` (active, inactive or background), `connectionState`, `remoteClient`, `casting` |
| `remote command result`, `remote command finished` | The command was handed to the engine (`outcome=accepted`) or refused at once (`failed`, `dropped`), then the engine's work ended | `command`, `ms` since the command arrived (a command held for the Cast session finishes late) |
| `command held`, `command released` | A command that starts playback waits for the Cast session to settle, then goes ahead | `outcome` (settled, gaveUp), `ms`, `sinceRemote` |
| `command` | A command reaches the speaker's client | `kind` (play, pause, seek, load), `outcome` (`sent`, `held` behind a load in flight, `dropped` without a client, `failed` a refused or aborted load), `sinceRemote` (ms since the remote command that caused it, within 30 s) |
| `command confirmed` | The next media status after a `sent` command | `kind`, `player`, `ms` since it was sent, `sinceRemote` |
| `now-playing published` | Now Playing info is published while casting | `item` (index in the play list only: no title, album or artwork), `playing`, `position`, `artwork` |
| `audio <event>` | The audio session changes: `activate`, `deactivate`, `volume watch started` / `stopped`, `listening began`, `interruption began` / `ended`, `route lost`, `media services reset` (and their failures, with the error domain and code) | `active`, `volumeWatch`, `listening`, `casting`, `category`, `otherAudioPlaying`, and `reason` where there is one |
| `model change=<old>-><new>` | Every `CastSessionModel.state` change | |
| `gck <message>` | SDK log, only with the SDK switch on | The allowlisted message (vocabulary words, small integers, error domains, `…`) |

The SDK switch is an allowlist, not a filter: a speaker's name, a title, a URL, a host, an address,
an id or a key cannot appear, whatever shape the SDK message has, because only vocabulary words,
small integers and error domains pass. What it costs is detail: most values show as `…`. A speaker
whose name is itself one of the vocabulary words (for example "Session") would show as that word.
It is off by default; turn it off when the run is done.
`bg tick` writes only while a Cast session exists or the model isn't idle.

### 0a: the current build, no switches

1. Plug in the phone. Start the raw capture before casting:

   ```sh
   make cast-diag-capture-raw OUT=$HOME/Desktop/cast-0a.log
   ```

   (`idevicesyslog --no-colors -o <file>`: everything the phone relays, including the
   `runningboardd` lines. It overwrites the file; Ctrl-C stops it.)
2. Reproduce, writing down the wall-clock time of each step: **T0** cast a story with at least
   two stories after it; **T0 + 1 min** lock; wait **20 min**; unlock and open the app and do
   nothing for 60 s, noting what the player shows at about 0, 5, 15 and 60 s; tap Play once and
   note where it plays; Ctrl-C the capture.
3. Filter:

   ```sh
   grep -E 'MagicWoodsPlayer' $HOME/Desktop/cast-0a.log > $HOME/Desktop/cast-0a-app.log
   grep -i -E 'runningboardd.*magicwoodsplayer|magicwoodsplayer.*(suspend|socket|jetsam|memorystatus|terminat)' $HOME/Desktop/cast-0a.log > $HOME/Desktop/cast-0a-os.log
   ```

   Read the design's "What to read" for the suspension, the SDK's path at the wake and a cold
   launch.

### 0b: the diagnostics build, NO then YES

Use the same speaker, the same story and the same 20-minute lock for both runs.

1. **Run NO.** Leave **Suspend Cast in background** off; turn **Cast SDK log** on if the SDK's
   own lines are wanted. Force-quit and reopen the app, then:

   ```sh
   make cast-diag-capture OUT=$HOME/Desktop/cast-0b-NO.log
   ```

   (`idevicesyslog --no-colors -p MagicWoodsPlayer -m cast-diag -o <file>`: the app's own
   `cast-diag` lines only.) In a second terminal also run
   `make cast-diag-capture-raw OUT=$HOME/Desktop/cast-0b-NO-raw.log` for the `runningboardd` lines.
   Do the 0a steps 2 to 3 of the protocol above, then Ctrl-C both.
2. **Run YES.** Turn **Suspend Cast in background** on in Settings, force-quit and reopen the app,
   confirm the capture's `launch` line says `suspendInBackground=yes`, and repeat with
   `OUT=$HOME/Desktop/cast-0b-YES.log`.
3. Backstop, right after a run: `idevicesyslog archive $HOME/Desktop/cast-0b.tar --age-limit 3600`,
   unpack it and open it with
   `log show --archive <dir> --info --predicate 'subsystem == "MagicWoods" OR subsystem == "MWPKit"'`.
   Whether the archive still holds `info` lines from 20 minutes earlier is unknown.
4. Read the two files against the design's table:

   | Observation | Means |
   |---|---|
   | `bg tick` stops within about 30 s of `bg enter`; `runningboardd` shows suspended | The app is suspended in the background (Q1 steps 2-3 confirmed) |
   | With NO, `fg enter` shows `connectionState=2`, `remoteClient=yes`, `statusAge` about 1200, then nothing for 10 s or more | A stale "connected" session: the wake path read a dead socket |
   | With NO, `sdk didSuspend reason=networkError` then `sdk didResume` within a few seconds | The SDK recovers by itself; the failure is the model's gate |
   | With YES, `sdk didSuspend reason=appBackgrounded` at `bg enter`, then `willResume` and `didResume`, then `status nonce=yes` within 5 s of `fg enter` | The designed path works |
   | With YES, no `didSuspend` at `bg enter` | The flag does nothing for an `audio`-mode app (the 4.6.1 rule) |
   | `didResume` but the first `status` has `nonce=no` or `player=idle` while the speaker audibly plays our story | A nonce or receiver-state problem |
   | `launch` after the lock (a new process id), `marker=yes` | The app was relaunched with a session to resume; the relaunch path matters |

   When the run is done, turn both switches off again.

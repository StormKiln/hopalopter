# Spotify handback (device experiment)

Part of the Spotify handover (#47, #48). iOS does not let a locked or backgrounded app open
another app, so Magic Woods cannot launch Spotify when the stories end. This is the first step
instead: **hand the audio session back**.

1. Before bedtime, a grown-up starts a Spotify album or playlist and then opens Magic Woods
   (the Bedtime sheet's **After bedtime** link helps with the first part).
2. **Start bedtime** plays the stories. Magic Woods' playback session (`.playback`, not
   mixable) interrupts Spotify, which pauses.
3. When the run ends (the sleep timer stops playback after the last story), Magic Woods
   deactivates its audio session with `.notifyOthersOnDeactivation`. iOS then tells Spotify the
   interruption is over with `shouldResume`, and a well-behaved player resumes.

**Whether Spotify does resume is the open question.** Nothing in the app can prove it; this
experiment on a real iPhone does. It decides what #47, #48 and #49 turn into.

## What the app does (unit tested, nothing to check here)

`AudioHandback` (MWPKit) is the rule, and `AudioSessionController.handBackIfStopped` applies it
right after the engine has settled, so the session is released well inside a second:

| Stop | Hands the audio back? |
| --- | --- |
| A sleep timer stopped playback: after N stories, end of story, or minutes | yes |
| The user stopped, or the story was unloaded, with nothing left loaded | yes |
| The library or the list ended (nothing left loaded) | yes |
| A user pause, mid-story (a timer may still be armed) | **no** |
| Still playing | no |
| Casting (the speaker plays; this phone's session is not the one in use) | no |
| Voice search or the Cast volume watch is using the session | no (left as they are) |

The log line is `audio handed back to other apps (sleepTimer)` or `(nothingLoaded)`, category
`audio-session`. It never contains the saved link.

## Set-up

- A real iPhone with the Spotify app, signed in. A Spotify album or playlist you can play (a
  Premium account is not needed by Magic Woods; Spotify's own limits apply).
- Magic Woods from this branch (a TestFlight build, or Xcode). Pick one or more listeners and
  make sure a story is available offline if you will test with the phone locked and the network
  off.
- On Home: **Bedtime options** (the **...** beside Start bedtime) > **Bedtime
  settings**. Under **After bedtime** hold the grown-ups card for 2 seconds, paste the album or
  playlist link from Spotify (Share > Copy link, or a `spotify:` URI) and tap **Save link**. A link
  that is not an album or playlist on open.spotify.com is refused with a message. Tracking
  (`?si=...`) is dropped when it is saved.
- Do not use the real family's saved link in notes or bug reports; paste the id only if you must.

## Experiment 1: one story, phone locked

1. In the Bedtime sheet, set **1 story**. Tap **Done**.
2. Reopen the sheet; tap **1. Start the playlist in Spotify**. Spotify opens (the app when it is
   installed, otherwise the web page). Press play there and let the music play.
3. Go back to Magic Woods (app switcher) and tap **Start bedtime**. Expected: the music stops
   (Spotify pauses) and the story plays.
4. Lock the phone and put it down. Wait for the story to end. The fade finishes, playback stops.
5. **Expected: Spotify resumes within a few seconds** of the story ending, with nobody touching
   the phone. Note the seconds from the end of the story to the first sound.

## Experiment 2: pausing mid-story does not resume Spotify

1. Play Spotify, then **Start bedtime** with 2 stories as above.
2. Part way through story 1 pause the story (the lock screen, Now Playing or the mini player).
3. **Expected: Spotify stays paused**, and stays paused for a minute or more. Pressing Play in
   Magic Woods resumes the story at once (the session was kept).
4. Let the run finish (or Stop it from Now Playing): now Spotify may resume (Experiment 1).

## Experiment 3: a long run (2 stories, about 30+ minutes)

1. Play Spotify, then **Start bedtime** with **2 stories** (the default). Lock the phone and leave
   it. Use stories that together run 30 minutes or more.
2. Do not touch it until the end. **Expected: Spotify resumes a few seconds after story 2 ends.**
   Also note whether the phone stayed awake long enough (it should: the audio keeps the app
   running), and that nothing else (a call, a notification sound, Siri) happened.
3. Repeat once with the phone **plugged in** and once **on battery** if you can.

## Also try (quick)

- Stop the story from Now Playing (not a pause): Spotify may resume, as the story is gone.
- Start a run, then change the sleep timer to **Off** by hand mid-story: nothing should start.
- With a Cast speaker connected: the stories play on the speaker and nothing is handed back (the
  phone's session is not in use). Spotify on the phone is untouched.
- Voice search, and the volume buttons with a speaker connected, behave as before.

## What to report back

For each experiment: **did Spotify resume (yes/no), and after how many seconds**, plus:

- iPhone model and iOS version, Spotify app version, and whether it was an album or a playlist.
- Premium or free Spotify account (free accounts may behave differently).
- Whether the phone was locked, and whether the screen was ever woken.
- For Experiment 2: whether Spotify ever started while the story was only paused.
- What Spotify did at the moment Start bedtime took the audio: paused (good), or kept playing, or
  stopped completely (it may need a tap to resume, which would mean this approach is not enough).
- Any `audio handed back` lines you can see in the Xcode console (Console.app, subsystem `MWPKit`,
  category `audio-session`).

If Spotify does not resume on its own, say so: that tells us the audio-session handback is not
enough, and #47/#48 move on to the account-linked approach.

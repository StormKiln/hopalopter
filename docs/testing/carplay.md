# CarPlay: manual test

CI can't drive CarPlay. `CarPlayModel` (MWPKit) has unit tests for the lists, the caps, the empty
states and the "nobody selected" routing (`CarPlayModelTests`). The templates and scene in
`App/Sources/CarPlay/` need this manual run.

## Where to run it

- **CarPlay Simulator (Debug build).** In the iOS Simulator app: I/O → External Displays →
  CarPlay. Debug simulator builds carry `com.apple.developer.carplay-audio` (ad-hoc signed;
  device builds don't), which the simulator honours. `xcrun simctl` can't open the CarPlay display, so this step is manual.
- **Real car or head unit.** Needs a build signed with the Apple-granted entitlement (see
  [../release.md](../release.md)). Required before the first TestFlight build with CarPlay.

Build and launch with history: `make app-build`, then
`make app-run SIM_ID=<udid> FRESH=1 ARGS="-SeedProfiles -SeedHistory"` (with stories in
DevContent: `make app-devfixture` or `make app-devcontent`). Then open the CarPlay display.

## Steps and expected results

1. **Tabs.** The app shows three tabs: Continue (play.circle), Stories (books.vertical),
   Listeners (person.2).
2. **Nobody selected.** On the phone, deselect everyone (Who's listening?), then connect CarPlay.
   It opens on Listeners, headed "Tap who's listening". In Stories, tapping a story switches to
   Listeners and nothing plays.
3. **Pick listeners.** Tap Ivy and Theo. Each gets a checkmark, and the header reads "Listen with
   Ivy and Theo". The phone's selection follows. The pick is applied when you leave the
   Listeners tab (or start a story), not on each tap.
3a. **Changing listeners mid-story.** While a story plays, open Listeners, turn everyone off,
   wait a few seconds, then turn Theo on and go back to Continue. The story never stops; from
   then on it records for Theo. If you leave Listeners with nobody selected, the story keeps
   playing for the previous listeners, and the phone doesn't ask who's listening.
4. **Continue.** Continue shows the continue story ("Legends, season 1, story 12") and up to six
   Up next stories, with covers. Tap the continue story: it plays from its saved place and Now
   Playing opens (title, cover, play/pause, skip). The row shows the playing indicator.
5. **Stories.** Tap a collection: one list opens with a section per season and rows like
   "Story 3, 12 min. Heard by Ivy". Tap a story: it plays and Now Playing opens. Go back and open
   a different collection: the old list is replaced, never stacked (one level below the tabs).
6. **Tap the playing story again:** Now Playing opens, playback isn't interrupted. Pause in Now
   Playing, then tap the story: it resumes.
7. **Disconnect.** While a story plays, close the CarPlay display (or unplug). Playback pauses,
   and the phone shows the story paused at that place. After the next sync, another device in
   the family shows the same place.
8. **Pairing guard.** Start pairing on the phone; while it runs, tap a story in CarPlay. Nothing
   plays.
9. **Casting.** While a story plays on a Cast speaker, connect and then disconnect CarPlay. The
   speaker keeps playing (the car isn't the speaker's audio route).
10. **Long lists.** On a head unit with a small item limit, a collection that doesn't fit starts
    at the continue story's season.

## Known limitation

If the family store failed to open, CarPlay shows "Open Magic Woods on your phone". Tapping
Retry on the phone doesn't refresh CarPlay. Disconnect and reconnect CarPlay (or relaunch the
app) to get the tabs.

Record the device or simulator, iOS version and each result.

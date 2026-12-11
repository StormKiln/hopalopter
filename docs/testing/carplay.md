# CarPlay: manual test

CI can't drive CarPlay. `CarPlayModel` (MWPKit) has unit tests for the lists (collections, seasons, stories), the caps,
the empty states, the single-season shortcut, the list the album/artist button opens (`levelsForCurrentStory`) and the "nobody selected" routing (`CarPlayModelTests`). The templates and scene in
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
5. **Stories.** Tap a collection with several seasons (Legends): a list of seasons opens, titled
   with the collection. Each row has the season's title ("Season 3"), "24 stories" (with
   ", 10 heard" when listeners are selected: stories every selected listener has heard, or
   ", all heard"), the season's art and a disclosure arrow. Tap a season: its stories open
   (rows like "Story 3, 12 min. Heard by Ivy"), titled "Season 3". Back returns to the seasons,
   Back again to the tabs. Tap a story: it plays and Now Playing opens. Back from Now Playing
   lands on the tabs. Open a different collection: the old lists are replaced, never stacked
   (the stack is the tabs, seasons and stories at most).
5a. **Single season.** Tap a collection with one season (Tales): its stories open directly,
   titled with the collection. There is no seasons list.
5b. **Playing indicator.** While a story of Legends season 2 plays, the Season 2 row in the seasons
   list shows the playing indicator, and the story's own row does in the stories list. Changing
   story moves it; pausing clears it.
5c. **Live updates.** With a seasons or stories list open, finish a story on the phone (or change
   who is listening): the heard counts and "Heard by" update in place without the list
   re-opening.
6. **Tap the playing story again:** Now Playing opens, playback isn't interrupted. Pause in Now
   Playing, then tap the story: it resumes.
7. **Disconnect.** While a story plays, close the CarPlay display (or unplug). Playback pauses,
   and the phone shows the story paused at that place. After the next sync, another device in
   the family shows the same place.
8. **Pairing guard.** Start pairing on the phone; while it runs, tap a story in CarPlay. Nothing
   plays.
9. **Casting.** While a story plays on a Cast speaker, connect and then disconnect CarPlay. The
   speaker keeps playing (the car isn't the speaker's audio route).
10. **Long lists.** On a head unit with a small item limit, a season that doesn't fit starts at the
    continue story (if it is in that season), else at its first story; a collection with more
    seasons than the limit shows the first ones.
11. **Template depth.** The audio-app limit is 5 templates (root included); the deepest this app
    builds is 3 (tabs, seasons, stories). If the car ever refuses the push, the stories take the
    place of the seasons in the open list (Back leaves the collection). Check the stack with
    Stories → Legends → Season 1 → a story → Now Playing → Back → Back: no crash, no blank
    screen.

12. **Go to the season (Now Playing's album/artist button).** With nothing loaded the button is
    off. Play a story of Legends season 2: on Now Playing the album/artist line becomes a button
    (the album reads "Legends of Magic Woods, season 2"). Tap it: Now Playing is replaced by the
    seasons list (titled "Legends of Magic Woods", Season 2 marked as playing) with Season 2's
    stories above it (titled "Season 2", the playing story marked), like Stories → Legends →
    Season 2. Back from the stories lands on the seasons, Back again on the tabs. For a
    collection with one season (Tales) it goes straight to the stories, titled with the
    collection. Tap another story: it plays and Now Playing opens. Tap the button, then quickly
    tap a collection in Stories: only the last navigation ends up on screen, never both. The
    stack is the tabs and two lists, the same depth as the drill-down.
13. **Album/artist button after a disconnect.** Close the CarPlay display and open it again: the
    button still works (the observer is added on connect and removed on disconnect).
14. **Sleep timer: After N stories.** Set **After 2 stories** on the phone and play in the car. The
    second story follows by itself and, at its end, playback stops with Now Playing showing that
    story paused (not playing); the next story does not start. Play in the car plays it again.
    CarPlay has no sleep-timer control and shows no fade; the checks are in
    [bedtime.md](bedtime.md).

## Search and Siri (iOS 27)

Both need a real car or head unit for the voice part. The CarPlay Simulator can show Search; it
can't hear Siri (try the phrases on the phone, below).

11. **Search (parked).** Stories starts with a Search row ("Type a story name"). Tap it: a
    keyboard and a search field open. Type "pond": matching stories list, best first, with
    "Legends, season 1, story 12" under each. Tap one: it plays and Now Playing opens, like Stories.
    Press the keyboard's search button: the same stories open as a list.
12. **Search with the car moving.** In a car that disables the keyboard while driving, the row
    reads "Available when parked" and does nothing. Parked again, it works.
13. **Nobody selected, search.** Deselect everyone; pick a search result: Listeners opens and
    nothing plays.
14. **Siri row.** While the keyboard is limited (driving), Stories shows a Siri row at the top.
    Tap it and say "Whisker on the Lam".
15. **Hey Siri.** With listeners selected, say each of these (the phone locked, the app closed):
    - "Hey Siri, play Whisker on the Lam on Magic Woods": the story plays from its saved place
      and Now Playing opens.
    - "Hey Siri, play Jerome on Magic Woods" and "... play to rome on Magic Woods": the story that
      mentions Jerome.
    - "Hey Siri, play Magic Woods" / "resume on Magic Woods": carries on with the story that was
      playing, else the Continue story.
    - "Hey Siri, play the next story on Magic Woods": the next story.
    - Nobody selected, any of the above: Siri says it couldn't, nothing plays, Listeners opens in
      CarPlay.
    - A name the library doesn't have ("play The Zebra Disco"): Siri says it can't.
    The first time, Siri may ask to allow Magic Woods (Settings, Siri).

## Known limitation

If the family store failed to open, CarPlay shows "Open Magic Woods on your phone". Tapping
Retry on the phone doesn't refresh CarPlay. Disconnect and reconnect CarPlay (or relaunch the
app) to get the tabs.

Record the device or simulator, iOS version and each result.

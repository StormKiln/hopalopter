# Play favourites (manual checks)

The "Play favourites" button (#60) plays the selected listeners' favourites as one list, in
library order or shuffled once, and stops after the last story. The list rules (Next, Previous,
the end of the list, offline, the sleep timer) are in [play-list.md](play-list.md); this run
checks the button, the shuffle toggle and what the unit and UI tests can't: real audio, VoiceOver
and a real speaker.

Unit tests: `PlayFavouritesTests` (MWPKit: the list the button builds, the hidden and double-tap
guards, the stale tap with nobody selected, the shuffle choice kept per device) and
`PlayListTests`/`PlaybackListTests` (the engine side). UI tests: `SmokeTests.testPlayFavouritesPlaysTheFirstFavouriteInLibraryOrder`,
`testLargeDynamicTypeKeepsTheNowPlayingHeartHittable` (reachable at the largest text size). The
accessibility audit is not run on Home with a Favourites row: it flags the row's existing texts
too (a changing "Dynamic Type font sizes are partially unsupported" or "Contrast failed" on
'Test Tales' or 'for Ivy and Theo', also with the new controls removed), so check step 10 by eye
or with the Accessibility Inspector.

Run it on a real iPhone before a TestFlight build that touches favourites or playback.

## What to expect

- The button and the **Shuffle** toggle sit under the "Favourites" heading on Home and under the
  title on "See all". They are not there when the selected listeners have no favourites. They
  stay while a Cast session exists: Play favourites then plays the list on the speaker, and the
  list survives an app relaunch (step 13 of [cast.md](cast.md)).
- Shuffle is **off** (in order) on first use and is remembered on this device, also after a
  relaunch. Each tap on Play favourites with it on shuffles again; the order then holds for that
  run (Previous goes back through the stories as they were played).
- The list is every story any selected listener has hearted, once each, in library order. A heart
  on a story that has left the catalog is skipped. The first story resumes from its saved place;
  later ones start at 0:00. After the last story playback stops; it does not repeat or go on into
  the library.
- Two quick taps start one run (the second is ignored for a moment after the first).
- Nobody selected: the Favourites row is not shown, so neither is the button (there is no
  disabled button). If the last listener is taken off just as the button is tapped, nothing starts
  and "Who's listening?" opens, as for a story.

## Steps and expected results

1. **In order.** Select Ivy and heart three stories out of library order (for example one from
   season 2, then two from season 1). Home shows the Favourites row with **Play favourites** and
   **Shuffle** under it. Tap Play favourites: the first story in library order plays (from its
   saved place), then the other two, from 0:00 each, then playback stops: the mini player shows
   the third story paused, no fourth story starts, no error banner.
2. **Shuffle.** Turn Shuffle on: VoiceOver says "Shuffle, on", and the button reads "Play
   favourites, shuffled". Tap it: the three stories play in an order that is the same three
   stories. Tap Next twice then Previous twice: they come back in the order they played. Force-quit
   and reopen: Shuffle is still on. Turn it off: "Play favourites, in order".
3. **Two listeners.** Select Ivy and Theo, each with different hearts (one story hearted by
   both). The list holds every one of those stories once. Listens and places are credited to both.
4. **See all.** With more than six favourites, open See all: the same two controls are under
   the title and behave the same.
5. **Hidden.** Clear every heart: the row and the button go. Select a listener with no hearts: the
   same.
6. **Casting.** Connect a speaker: the button and Shuffle stay on Home and See all. Tap Play
   favourites: the favourites play on the speaker in the list's order, and stop after the last
   (step 13 of [cast.md](cast.md)). Force-quit and reopen the app: the list carries on (no timer
   needed). Also start Play favourites on the phone, *then* cast: the list moves to the speaker.
7. **Double tap.** Double-tap Play favourites: one run starts (the first story plays once, from
   one start; the listen count and place are not touched twice).
8. **VoiceOver.** The button is read "Play favourites, in order" or "Play favourites, shuffled"
   and the toggle "Shuffle, on/off, switch button". Both are reachable in the swipe order right
   after the heading.
9. **Large text.** Set the text size to the largest accessibility size: both controls wrap and
   stack, are whole on screen once scrolled to, and can be tapped. (The Play button on Now
   Playing can clip on small phones at this size: #96, unrelated.)
10. **Contrast.** In light and dark, the button (page colour on ink) and the toggle (ink on card,
    outlined; page colour on ink when on) are as readable as the other Home controls.

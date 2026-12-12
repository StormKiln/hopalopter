# Kid mode: the screen (manual checks)

Logic is unit tested in MWPKit (`KidModeStateTests`: the gate on enter and exit, the child's
place and its sync op; `KidModeFlowTests`: a paused or playing story on entering and leaving,
with the saved places and queued sync ops checked per profile; `KidScreenModelTests`: the big
story, the next tiles, the empty library). The UI tests in `SmokeTests` (`testKidMode...`) drive the screen, the
hold and the Dynamic Type case on a simulator. XCUITest has no public multi-finger hold, so they
check that ONE finger does not leave (a real press), drive two fingers through a small helper over
XCUITest's private event synthesizer (`MultiTouch`: two fingers leave; one for 1 s, a lift at 1 s
and three fingers do not), and run the recognizer with one finger under the DEBUG
`-KidModeOneFingerHold` where a test only needs to leave. The synthesizer cannot land fingers one
after another, so the rules for that (`GrownUpHoldTracker`: fingers landing 0.08 to 1.5 s apart, a
third finger, a lift, drift, a cancel) are unit tested in MWPKit, and this run checks what the
tests can't: real hands, fingers landing at different moments, real audio, VoiceOver and a
speaker.

Run it on a real iPhone (and an iPad) before a TestFlight build that touches kid mode.

## Starting

1. Family tab: **Start kid mode** is not there while it is locked. Hold the **For grown-ups** card for 2 s:
   it appears under Listeners. Tap it, pick a listener.
2. The tabs, mini player and Family are gone: one arched picture, a very large play, the story's
   title, up to four tiles of the next stories, and a small **Grown-ups** lock at the top right
   (at least 132 x 64 pt: room for two fingers).
   Family is locked again behind you.
3. A story that was **playing** keeps playing across the change (no gap, no restart), with the
   child as its listener from then on.
4. A story that was only **paused** is put away: the grown-ups' place in it is kept as it is (also
   past 90%: it is not reset or counted as heard), the child gets nothing written, a sleep timer
   the grown-ups set is turned off, and the screen shows the child's own Continue story (or the
   first story). A playing story keeps its sleep timer.
5. A relaunch while a Cast speaker is playing adopts that story for the selected listeners (the
   child in kid mode, the grown-ups otherwise), as for any relaunch; that is accepted.

## The child's side

- Tap the picture or the big play: the story plays as that listener (pause and resume from
  where they were). Tap a tile: that story starts at its saved place; Next is not on this screen.
- There is no search, Cast, AirPlay, sleep timer, Settings, Family, delete or download anywhere.
  Swipe from the edges: nothing else opens (the lock screen and Control Center stay; that is #53).
- With no history the first story of the first collection is shown. With no stories at all the
  screen says "Ask a grown-up to add stories".
- Largest text size (Settings > Accessibility > Display & Text Size > Larger Text): the lock stays
  at the top, the play and the tiles are whole and the page scrolls to them.
- Reduce Motion on: no springing; presses fade.
- VoiceOver: the play reads "Play <title>" / "Pause <title>"; a tile reads "Play <title>"; the
  lock reads "Grown-ups only" with its hint "Hold with two fingers for 2 seconds", and its action
  "Leave kid mode" (rotor, Actions) asks to confirm. VoiceOver users leave with that action, not
  the hold. (UI tests cannot perform a custom action: check this one by hand.)

## Leaving

1. A tap on the lock does nothing. **One finger** held on it, for 2 s or 10 s, does nothing and
   shows no line. Two fingers held for less than 2 s do nothing. A line fills along the lock's
   foot while **two fingers** are held.
2. Lay two fingers on the lock and hold for 2 s: the normal app returns on Home. The grown-ups'
   earlier listeners are back. Lifting either finger before 2 s, or dragging them well away
   (about 20 pt), cancels: the line disappears and kid mode stays on. A child gripping the
   phone with a thumb on the lock does not leave.
   The fingers need not land together: put one down, then the second a moment later (try about
   0.1 s, 0.3 s and 0.5 s apart). The line starts when the second lands and 2 s after that it
   leaves. A third finger landing at any time during the hold cancels it, and a hand flat on the
   corner (three or more fingers) never leaves.
3. A story that is **playing** keeps playing with the child still its listener, whoever the
   grown-ups had chosen (or nobody): "Who's listening?" does not open. This covers **that story
   only**: when it ends and the next one starts, or on Next or Previous (Now Playing, lock
   screen, CarPlay, Siri), the grown-ups' choice applies from the start of the new story (with
   nobody chosen, "Who's listening?" asks, as at launch). Check Family or Stories afterwards: the
   grown-ups' profiles have no place saved in the child's story. The other way round too: after
   Next, the child's Continue is still the story they heard (at its place), and the new story is
   saved for the grown-ups from its first second, with nothing of it saved for the child. Nobody
   chosen: Next stops instead of starting a story for nobody. Previous within the same story
   (restart) and a Cast handover keep the child as the listener.
4. A story that was only **paused** is put away first: the child's place is kept as it is (also
   past 90%), nothing is written to the grown-ups, a sleep timer set for it is turned off, and
   with nobody chosen "Who's listening?" asks, as at launch.
5. Hold the lock with two fingers again later: it works every time (the gate is locked again after each exit).

## The removal notice

1. Delete the kid-mode listener from another device (or from Family before leaving kid mode on a
   second device) so that kid mode turns itself off.
2. "Who's listening?" opens with "The listener for kid mode was removed" in a card. Tap it, close
   the screen, relaunch: it stays. Hold the card for 2 s (one finger, as on Family): it goes.

## Launch arguments (DEBUG)

`-KidMode Ivy` starts in kid mode for the listener of that name (with `-UITestFixture` or
`-SeedProfiles`). `-KidModeOneFingerHold` makes the lock corner's hold take one finger (the same
recognizer and hooks), for UI tests only.

# Kid mode: the screen (manual checks)

Logic is unit tested in MWPKit (`KidModeStateTests`: the gate on enter and exit, the held empty
selection, the child's place and its sync op; `KidScreenModelTests`: the big story, the next
tiles, the empty library). The UI tests in `SmokeTests` (`testKidMode...`) drive the screen, the
hold and the Dynamic Type case on a simulator. This run checks what they can't: real hands, real
audio, VoiceOver and a speaker.

Run it on a real iPhone (and an iPad) before a TestFlight build that touches kid mode.

## Starting

1. Family tab: **Start kid mode** is not there while it is locked. Hold the page for 2 s: it
   appears under Listeners. Tap it, pick a listener.
2. The tabs, mini player and Family are gone: one arched picture, a very large play, the story's
   title, up to four tiles of the next stories, and a small **Grown-ups** lock at the top right.
   Family is locked again behind you.
3. A story that was playing keeps playing across the change (no gap, no restart).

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
  lock reads "Grown-ups only" with its hint, and its action "Leave kid mode" asks to confirm.

## Leaving

1. A tap on the lock does nothing. A press shorter than 2 s does nothing. A line fills along the
   lock's foot while it is held.
2. Hold it for 2 s: the normal app returns on Home. The grown-ups' earlier listeners are back.
3. If nobody was chosen for the grown-ups on this device and a story is playing, it keeps
   playing and "Who's listening?" does not open. (Paused, it does ask, as at launch.)
4. Hold the lock again later: it works every time (the gate is locked again after each exit).

## The removal notice

1. Delete the kid-mode listener from another device (or from Family before leaving kid mode on a
   second device) so that kid mode turns itself off.
2. "Who's listening?" opens with "The listener for kid mode was removed" in a card. Tap it, close
   the screen, relaunch: it stays. Hold the card for 2 s: it goes.

## Launch arguments (DEBUG)

`-KidMode Ivy` starts in kid mode for the listener of that name (with `-UITestFixture` or
`-SeedProfiles`).

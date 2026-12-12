# Start bedtime (manual checks)

The "Start bedtime" button on Home (#44) plays the listeners' Continue story and sets the sleep
timer to **After N stories** (N is 2 until changed) in one tap. The timer, the stop and the fade
are in [bedtime.md](bedtime.md); this run checks the button, the Bedtime sheet and what the unit
and UI tests can't: real audio, VoiceOver and a real speaker.

Unit tests: `StartBedtimeTests` (MWPKit, in `ViewModelTests.swift`: the button and its hint, the
count and where it is kept, the story chosen, a run already on, the offline message, the double
tap) and `CastBedtimeTests.startBedtimeWhileCastingPlaysOnTheSpeakerWithTheStop`. UI tests:
`SmokeTests.testStartBedtimePlaysTheContinueStoryWithTheChosenCount` (start, the sheet, the next
tap uses 3) and, at the largest text size, `testLargeDynamicTypeKeepsTheNowPlayingHeartHittable`
(the button, its menu and the sheet's buttons). `testAccessibilityAudits` audits Home with the
button on it.

Run it on a real iPhone before a TestFlight build that touches Home, the sleep timer or playback.

## What to expect

- The button sits under the Continue card, with a menu (**...**, "Bedtime options") beside it. It
  reads "Start bedtime" and the count under it ("2 stories"). It is there whenever the catalog has
  a story; with nobody selected it is dimmed and cannot be tapped, and VoiceOver reads "Choose who
  is listening first".
- A tap plays the listeners' Continue story from its saved place (with no history, the first story
  of the first collection) and sets **After N stories**: Now Playing's Sleep tile reads "Story 1
  of 2". The story playing is story 1, so story 2 plays and playback stops at its end, with the
  fade, as in bedtime.md. Nothing else happens: no dimming, no locking.
- Tapping again starts a new run from story 1, whatever run was on. Two quick taps start one run.
  If that story is already playing it is not restarted; the timer is set on it.
- The menu's **Bedtime settings** opens the **Bedtime** sheet: **Fewer stories** and **More
  stories** (1 to 5) around the count, and Done. The count is kept on this device (not synced),
  also after a relaunch. The count has no grown-up hold: the issue doesn't ask for one. The sheet's
  **After bedtime** link (Spotify) does: see [spotify-handback.md](spotify-handback.md).
- A story that cannot start (offline and not downloaded) shows "This story isn't downloaded yet."
  and leaves the sleep timer off. Nothing stays armed for later.
- While a Cast session exists the story plays on the speaker, by the same rules as any story
  (held while the session settles, rejoining a lost speaker): the speaker's queue carries the
  stop after story N (see step 12 of bedtime.md).

## Steps and expected results

1. **Two stories.** Select Ivy. Tap **Start bedtime**: the Continue story plays, the mini player
   shows it, and Now Playing's Sleep tile reads "Story 1 of 2". Seek to near the end: story 2
   starts ("Story 2 of 2"), and at its end playback stops and the tile goes back to "Sleep".
2. **Change the count.** Tap the menu beside the button, then **Bedtime settings**. **More
   stories** makes it "3" ("story" for 1, "stories" otherwise); the buttons stop at 1 and 5. Done.
   The button now says "3 stories"; tap it: the tile reads "Story 1 of 3". Force-quit and
   reopen: the button still says "3 stories".
3. **Nobody selected.** Open Who's listening and clear everyone (or use a new profile set):
   the button is dimmed. With VoiceOver, it reads "Start bedtime, dimmed" and the hint "Choose
   who is listening first".
4. **No history.** On a family with no listens, the button plays the first story of the first
   collection (the one the Continue card offers).
5. **Offline.** Turn off the network with a story that is not downloaded: the tap shows the
   existing "isn't downloaded yet" message; the Sleep tile stays "Sleep".
6. **Casting.** Connect a speaker, then tap Start bedtime: the story plays on the speaker, the tile
   reads "Story 1 of 2", and with the phone locked the speaker stops after story 2 (as
   bedtime.md step 12). Also tap it while the speaker is reconnecting: the story waits for the
   session and then plays on the speaker, not over it on the phone. If you pause (or start another
   story) while it waits, the tap is cancelled: nothing plays and the timer stays off.
7. **Replacing a run.** During story 2 of a two-story run, tap Start bedtime: story 2 is the
   Continue story and is already playing, so it carries on (no restart, no jump back) and the tile
   reads "Story 1 of 2": it is now the first of a new two-story run, so one more story follows
   and then it stops. Pause it and tap Start bedtime again: it resumes from where it was, and the
   tile still reads "Story 1 of 2". A story that was part-way through when you tapped counts as
   story 1 in full; the count does not know how much of it was already heard.
8. **VoiceOver.** The button is read "Start bedtime, 2 stories" with the hint "Plays <story>, then
   stops after 2 stories." The menu is "Bedtime options". In the sheet, the count is one element
   ("Stories, 2") that swipe up and down changes; Fewer stories and More stories are buttons.
9. **Large text.** At the largest accessibility size the menu stacks under the button; both are
   whole and tappable once scrolled to. In the sheet the count sits above the two buttons, and
   Done is reached by scrolling.
10. **Contrast.** In light and dark, the button (page colour on ink) and the menu (ink on card,
    outlined) are as readable as the other Home controls; dimmed, the button is exempt.

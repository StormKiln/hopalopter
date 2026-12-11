# Bedtime: sleep timer "After N stories" and the volume fade (manual checks)

The logic has unit tests in MWPKit: `PlaybackBedtimeTests` (count, Next, Previous, choosing a
story, library end, the fade curve and when the volume comes back), `CastBedtimeTests` (the
speaker's queue, following the speaker, catching up after the app was suspended),
`RemoteQueueTests` (which queue item stops the speaker) and the Now Playing model tests (tile
label). This run checks what they can't: real audio, the lock screen, CarPlay and a speaker.

Run it on a real iPhone before a TestFlight build that touches the sleep timer or playback.

## How the timer counts (what to expect)

- The story playing when you set **After N stories** is story 1, wherever it is (paused, half
  way). Pausing, resuming or choosing the same story again adds nothing.
- Each story that starts after it adds one: Next, the next story following on by itself, or a
  story you pick from a list. **Previous never adds one** (to the same story or an earlier one),
  so going back never lengthens the night: it stops at the end of the story you went back to.
- When the story numbered N plays to its natural end, playback stops there, the listen is
  recorded, and the timer turns itself off. The next Play is not limited.
- If the library runs out of stories first (the last story ends before the count), it stops there
  and the timer turns itself off, so nothing stays armed for tomorrow.
- Tapping Next in the last story of the run starts one more story; that story is then the last
  one and stops at its end.
- Setting any other option, or Off, cancels the count. Choosing **After N stories** again starts a
  new count: the story playing is story 1.
- The tile under the title shows "Story 1 of 2" while a run is going ("2 stories" if nothing is
  loaded yet).

## The fade

- Only in the **last story of an After N stories run** (also the library's last story, where the
  run ends anyway), and only when playing on the phone. End of story and minutes never fade; a
  speaker is not faded yet (a later issue).
- The volume falls in a straight line over the last 60 seconds of **wall time** (at 1.5x speed
  that is the last 90 s of the story) and reaches silence at the end. A story shorter than 60 s
  fades over its whole length. It follows the player's position once a second.
- Pausing, seeking (scrubbing, +/-15 s), Previous, Next, stopping, or changing the timer puts
  the volume back to full at once. Resuming inside the last minute starts at the volume for that
  place (the fade picks up, it doesn't blast). After the run the volume is full again.

## Steps and expected results

You need at least three stories in a row, one listener selected, and headphones or the speaker
at a low-ish volume so the fade is easy to hear. Stories are 10 minutes or more: seek to near the
end of each (the scrubber, or skip forward) instead of waiting.

1. **Two stories.** Play story 1, open Now Playing, tap **Sleep**: the menu has Off, End of
   story, 15, 30, 45 minutes, **After 2 stories** and a submenu **After 3 or more stories** (3 to
   9). Choose **After 2 stories**: the tile reads "Story 1 of 2" with the moon filled in.
2. **Runs on, then stops.** Seek story 1 to its last 20 s. Story 2 starts by itself and the tile
   reads "Story 2 of 2". Seek story 2 to its last 70 s and listen: for the last minute the volume
   falls steadily and the story ends in silence. Playback stops; story 3 does not start. The tile
   is back to "Sleep" (timer off). After the next sync stories 1 and 2 have one listen each and
   story 3 has none. Tap Play: the volume is full from the first second.
3. **Next counts.** Set **After 2 stories** during story 1 and tap Next. Story 2 plays; the tile
   reads "Story 2 of 2". Let it end (seek to the end): it stops there, with no fade in story 1.
4. **Previous doesn't add.** Set **After 2 stories** in story 1, let story 2 start, then tap
   Previous twice within 5 s of starting (back to story 1). Seek story 1 to its end: it stops
   there, and story 2 does not play a second time.
5. **Choose another story.** Set **After 2 stories** in story 1, then pick a different story from
   the list: the tile reads "Story 2 of 2" and it stops at the end of that story.
6. **No fade before the last story.** During story 1 of a two-story run, seek into its last
   minute: no fade. Seek into the last minute of story 2: it fades.
7. **Fade cancels on touch.** In the last minute of the final story, once it is clearly quiet:
   tap Pause (the volume is full when you press Play again and then falls to the level for that
   place), drag the scrubber back (full volume at once), tap Previous, and change the sleep
   option to Off (full volume at once). Each time the sound jumps back to full, never glitches.
8. **Speed.** Set 1.5x and repeat step 2: the fade starts 60 seconds before the end by the
   clock, not 60 seconds of story.
9. **End of the library.** Play the last story of the library with **After 5 stories**: it fades
   in its last minute and stops, and the timer turns itself off.
10. **Locked phone (local).** Set **After 2 stories**, seek story 1 to its last minute, lock the
    phone and leave it. Story 2 plays and stops at its end, the lock screen then shows story 2
    paused (not playing) with its full length elapsed, and the lock-screen Play plays it again
    from the saved place. The fade is heard with the phone locked. **Another story starting after
    story 2 blocks the build.**
11. **CarPlay.** Connect to CarPlay, play story 1 and set the timer from the phone. Story 2 follows
    on the car's screen; after its end the Now Playing screen shows it paused, and tapping Play
    in the car plays it again. (CarPlay has no sleep-timer control: it follows the engine.)
12. **Casting.** Follow the **After 2 stories** steps in [cast.md](cast.md) (step 8.6 and the
    relaunch catch-up check): the speaker stops after story 2 with the phone locked, with no fade
    (the speaker isn't faded yet).

Record the result. A story that starts after the Nth, a fade that doesn't come back to full when
the listener touches the controls, or a stuck "Story N of N" tile blocks the build.

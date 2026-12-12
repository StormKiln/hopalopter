# Play list: "play these stories in this order, then stop" (manual checks)

The engine can be given a list of stories (`PlaybackEngine.play(list:shuffled:listeners:)`,
`AppAudio.play(list:shuffled:listeners:)`). The Play favourites button (#60, see
[play-favourites.md](play-favourites.md)) is the first caller, so these checks can start from it.

## The queue model (what to expect)

- **Library mode** is the default: Next, Previous and the auto-advance walk the whole library
  (seasons, then the next collection) as always.
- **List mode** starts with the list and follows it: Next, Previous, the auto-advance, the lock
  screen and CarPlay buttons, the sleep timer's count and a Cast speaker's queue all use the list's
  order. **The list ends at its last story**: Next there does nothing (no error, and Next is
  greyed out on the lock screen), and when the last story ends playback stops. It never carries
  on into library order.
- The first story of a list starts like a story picked in the library: it resumes the earliest
  saved place among the listeners (0:00 if that is within 5 s of the end). Every later story
  starts at 0:00 (a saved place is overwritten, as with Next). A story counts as heard at 90%,
  places and listens sync as usual.
- **Shuffle** is decided once, when the list starts, and kept for the run: Previous goes back
  through the stories actually played, and a speaker's queue has the same order.
- **Choosing a story in the app, CarPlay or Siri:** if the story is in the list, the list goes on
  from it; if it is not, the list is cleared and library order resumes from that story. Stopping
  (removing the last listener, or removing downloads) clears the list.
- A story that has left the catalog is skipped. **Offline**, a story that isn't downloaded is
  skipped too (the downloaded ones still play); the list ends quietly when none is left, and
  Next with none left says "This story isn't downloaded yet."
- The list is **not kept across a relaunch** on the phone: Continue still offers the story that
  was playing, and starting the list again is up to the button. The exception is a list on a
  speaker (with or without a sleep timer): its story ids are saved with the speaker's queue
  tag for 6 hours, and a speaker adopted after a relaunch goes on following the list (see
  step 13 of [cast.md](cast.md)). If one of those stories has left the catalog, the speaker
  carries on in library order from its story instead.

Unit tests: `PlayListTests`, `PlaybackListTests` (order, Next, Previous, end of list, leaving the
list, offline, sleep timer, lock screen), `CastListTests` (the speaker's queue, catch-up) and the
list cases in `RemoteQueueTests`.

## Steps and expected results

1. **Order.** Start a list of three stories that are not in library order. They play in the list's
   order (the first resumes where it was left, the others start from 0:00), then playback stops
   after the third (the mini player shows it paused, no other story starts, no error banner).
2. **Next and Previous.** Next on the last story does nothing, and the lock screen's and
   CarPlay's Next are greyed out. Previous within 5 s goes back through the list; at the first
   story it restarts it; after 5 s it restarts the story.
3. **Shuffle.** Start the list shuffled. Next three times, then Previous three times: the stories
   come back in exactly the order they were played.
4. **Leaving the list.** Mid-list, pick a story that is not in the list: it plays, and when it
   ends the story after it in the library follows (the list is gone). Pick a story that is in
   the list instead: the list goes on from it.
5. **Sleep timer.** Start a list of four stories with **After 2 stories**: it stops at the end
   of the second story, the third never starts. With **End of story** it stops after the current
   one. With a list of two stories and **After 5 stories** it stops at the end of the list.
6. **Offline.** Download some of the list's stories, turn on aeroplane mode: the list plays the
   downloaded ones in order and skips the others.
7. **CarPlay and the lock screen.** Do steps 1 and 2 from the lock screen and from CarPlay's Now
   Playing; the buttons act on the list.
8. **Casting a list.** See step 13 of [cast.md](cast.md).

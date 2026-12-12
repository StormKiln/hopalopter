# Now Playing: "Go to Season" (manual checks)

The pure parts have unit tests in MWPKit (`StoryPlaceTests`, `CollectionModelTests`, the Now Playing
model). The SwiftUI wiring has UI tests (`SmokeTests`: `testNowPlayingSeasonLinkOpensTheCollection`,
`testMiniPlayerMenuGoesToTheStorysCollection`, and the season link in
`testLargeDynamicTypeKeepsButtonsHittable`). The UI-test fixture has one collection with one
season, so these checks need the real library (or `make app-devfixture`, 2 collections) for a
collection with several seasons.

Where it goes: the Home tab. Home's stack is replaced (collection on top, Back returns to Home),
which is also where the app opens when it starts in a collection. On iPad, Home is selected in the
sidebar.

## Steps and expected results

1. **Link text.** Play story 10 of Legends season 3 and open Now Playing. Under the title is a
   link, where the subtitle line used to be: "<collection title> · Season 3 · Story 10 ›" (the
   season's title when it has one; just the collection and story for a one-season collection).
   A story whose title already has a number after a hash ("Q&A #12") leaves "Story N" out.
2. **Go to the season.** Tap it. Now Playing closes, the Home tab shows the collection with
   Season 3's chip selected, and the list is scrolled so story 10 (in the highlight colour) is
   in the middle of the screen with its neighbours. Tap another story: it plays; the mini player
   follows.
3. **Back.** Back (or the swipe) from the collection goes to Home, not to wherever you were.
4. **Another tab.** Start on Family or Stories, then repeat: it switches to Home.
5. **Already there.** On the collection screen, pick Season 1's chip, open Now Playing and tap the
   link: Season 3 comes back and the story scrolls into view again.
5a. **Once only.** After step 2, pick Season 1's chip, go to Family and back to Home (on iPad,
   Family and Home in the sidebar): the collection still shows Season 1, where you left it. The
   season and the scroll happen when the link is tapped, never when the screen comes back.
6. **Single season.** For a collection with one season (Tales) the link reads just the
   collection ("Tales ›"), and VoiceOver says "Go to Tales". It opens the collection scrolled to
   the story.
7. **Mini player.** Touch and hold the mini player: the menu has "Go to Season" ("Go to
   Collection" for a one-season collection). It does the same as the link, without opening Now
   Playing first. With VoiceOver, the mini player has the same item among its actions (next to
   "Open player").
8. **iPad (split layout).** Repeat 1, 2 and 7 on an iPad (or a regular-width window): the sidebar
   selects Home, and the detail column shows the collection on the season, scrolled to the story.
   The mini player card stays at the foot of the detail column on the pushed collection too.
   Then the sidebar (the UI tests cover the full-screen sizes in both orientations, and a window
   dragged narrow until the system collapses the sidebar):
   - On Home, tap the sidebar's own Hide Sidebar button: Home's empty navigation bar shows the
     system's Show Sidebar button at its top left, clear of the greeting, the card centres
     under the whole window, and the button brings the sidebar back. Same on Stories and Family.
   - Push a collection, Hide Sidebar, Back: the root has the Show Sidebar button.
   - Narrow window (a resizable window of about 700 to 800 pt wide, where the system collapses
     the sidebar by itself): the button is clear of the window's close, minimise and zoom
     controls. The sidebar it opens is an overlay when it does not fit beside the screen; the
     mini player card then sits to the right of it, not under it, and goes back to the middle
     when the sidebar is put away (Hide Sidebar, or choosing a section). The same holds on a
     pushed screen. (The UI test does this on a root screen; a pushed screen is the same
     mechanism, whether the sidebar is in the window.)
   - iPhone: Home, Stories and Family still have no navigation bar.
   - VoiceOver, on the card: the rotor's actions still list "Open player" and the Go to Season
     item (the card is an accessibility container, with the title and the two buttons inside it).
9. **VoiceOver and Voice Control.** The link is read as a button: "Go to Season 3 of Legends of
   Magic Woods, story 10 playing". Double-tap goes to the season. With Voice Control, "Tap Go to
   Season" and "Tap" plus the link's words work.
10. **Largest text.** Settings, Accessibility, Display & Text Size, Larger Text, drag to the
    largest: the link wraps onto several lines, none is cut off, and Play is still on screen.
11. **Nothing loaded / story not in the catalog.** With no story there is no mini player and no
    link. A story the catalog no longer has shows no link.

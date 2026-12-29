# Content

Audio and artwork live here but are not committed (see `.gitignore`); only this README and
`metadata.example.yaml` are tracked.

## Layout

```
content/
  metadata.yaml                      # copy of metadata.example.yaml, edited
  art/legends.jpg                    # artwork (.jpg/.png), referenced from metadata.yaml
  legends/                           # collection id
    season-01/
      1 The Pumpkin of Magic Woods (Part I).m4a
      6 Cookie KItten.m4a
```

Write numbers without leading zeros in `metadata.yaml` and filenames (`6 Title`, not `06`).
Season folders may be `season-1` or `season-01`. Artwork paths must be relative and live under
`art/`. Collection ids are lowercase letters, digits and `-`.

Episode files are named `<number> <title>.m4a` (or `.mp3`). The title is used exactly as
written; the number orders the episode. Hidden files are ignored. Any other extension, a
repeated number, an unparseable name, or a season folder with no entry in `metadata.yaml`
fails the build and lists every problem.

## metadata.yaml

Per collection: `id`, `title`, optional `subtitle`, `description`, `artwork`, `accentColor`.
Per season: `number`, optional `title` (default `Season N`), `description`, `artwork`, `order`
(default: the number; seasons are shown by `order`, so a season can be moved without changing its id).
Per episode (optional, under a season's `episodes:` keyed by number): `title`, `description`,
`artwork`, `after`. See `metadata.example.yaml`.

### Placing an episode in the middle of a season (`after`)

An episode's id (`<collection>-s<season>-e<NN>`), its audio key and its listen/progress history
all come from its file number, so a story added later cannot take a number in the middle.
Give it the next free file number and place it with `after: <file number>` (`0` = first): it
then sits directly after that episode (several after one anchor keep number order; an anchor may
itself be placed). In a season that uses `after`, the catalog's `number` and `order` are the
story's position (1, 2, 3 ...) so "Story N" in the app reads in order; ids and audio keys never
change. Seasons without `after` are unchanged.

## Make targets

- `make content-build` writes `content/catalog.json` (version = current unix time) so you can
  inspect it.
- `make content-sync [MWP_BUCKET=<bucket>] [MWP_DISTRIBUTION=<cloudfront-id>]` (defaults: the Actions
  variables of the same names, see `docs/release.md`) builds the catalog
  itself (no need to run `content-build` first), uploads changed audio and artwork (compared by
  SHA-256), then `catalog.json` last. With a distribution it invalidates `/catalog.json` and any
  media object that replaced an existing one.

`content-sync` builds the catalog itself, so it always matches the media uploaded. It never
deletes: renaming an episode title (which changes its audio key) or removing an episode leaves
the old object orphaned in the bucket; remove those by hand if you care about the storage.

## Patreon import

`make content-patreon` fills `content/` from the patron's private Patreon RSS feeds: story
descriptions, artwork and the stories the library does not have yet. It is a dry run unless you
add `APPLY=1`. The importer is `scripts/patreon-import.py`; its tests are
`make content-patreon-test`.

```
make content-patreon                    # dry run: print the plan, write nothing under content/
make content-patreon APPLY=1            # download, write metadata.yaml, art/ and the new audio
make content-patreon APPLY=1 FORCE=1    # also replace hand-written descriptions and artwork
```

Variables: `CONTENT_DIR` (default `content`), `PATREON_FEEDS` (default
`~/.config/hopalopter/patreon-feed.url`: one feed URL per line; the URLs are secrets, so the file
stays outside the repo), `PATREON_OVERRIDES` (default `<CONTENT_DIR>/patreon-overrides.yaml`),
`PATREON_CACHE` (default `~/.cache/hopalopter/patreon`).

**Feeds to collections.** A feed's channel title picks the collection (the table `COLLECTIONS` at
the top of the script): "Legends of Magic Woods" is `legends`, "The Worlds Beyond Magic Woods" is
`worlds-beyond`, "MORE Magic Woods!" is `magic-woods`, "Magic Woods Questions" is `questions`.
`questions` is created if it is not in `metadata.yaml` (title "Magic Woods Questions", subtitle
"Author Q&A", one season "Questions", episodes numbered by their "Questions #N" title, the
channel image as collection artwork) and goes after the other collections. An unknown channel
title is an error.

**Matching.** Each feed item is matched to a library story of the same collection only: the
title without its "Chapter N:" / "Bonus ...:" prefix is normalised (ASCII, lowercase, no
apostrophes, punctuation as a space) and compared. What is left is matched fuzzily, but only
against library stories that sit between the stories of the nearest exactly matched chapters
before and after it, and only if the titles are alike (a title that is the other plus whole
words counts; so does one part of an "A / B" title, and one feed item can then cover two library
stories). Every fuzzy match is listed in the report. A pair that is not clearly the best for
both sides, a normalised title that is not unique, or a chapter that would be imported as new
while unmatched library stories sit where it belongs (between the stories of its neighbouring
chapters, or after the last one), is **ambiguous**: the run exits non-zero
and nothing is written until you resolve it in the overrides file.

**What it writes.**

- *Descriptions.* HTML to plain text (entities decoded, whitespace collapsed, paragraphs kept)
  into each matched or new episode's `description`. A non-empty description that differs is kept
  unless `FORCE=1`.
- *Artwork.* Each season's most common cover image (by content hash) becomes the season
  `artwork`; a story whose image differs gets its own episode `artwork`. Files are
  `art/<collection>/s<NN>.jpg`, `art/<collection>/s<NN>-e<NN>.jpg` and
  `art/<collection>/collection.jpg` (the channel image, if the collection has none), re-encoded
  as JPEG with `sips` (macOS), at most 1400 px, normally well under 1 MB. Existing `artwork`
  entries are kept unless `FORCE=1`, and a story's own artwork is then judged against the season
  artwork already in use (the image its settled stories share), not the feed's newest majority.
- *Missing stories.* Chapters between two library stories go into that season with the next
  free file number and an `after:` that places them in chapter order (see above); a chapter
  between two seasons goes to the season the feed says (`itunes:season`), else it is ambiguous.
  Existing files are never renamed or renumbered, so existing ids and audio keys stay. A new
  story is placed after the last library story of any lower chapter, and the result must be in
  chapter order around it (an inversion already in the files is left alone). Chapters
  past the last library chapter form new seasons numbered after the existing ones, titled
  "Season N", split where the feed's season number changes (without feed season numbers: where
  the cover image changes); chapters of the feed season the last library season belongs to are
  appended to it. Bonus stories/episodes go to a season titled "Bonus Stories", ordered by
  publication date. Season ids never change, so when later chapter seasons get numbers above the
  Bonus season, the importer gives Bonus an `order` above all of them (every run), keeping it last. Files are named `<N> <Title>.<ext>`, the title with `/ \ : | * ? < >`
  replaced or removed and apostrophes and quotes curled like the rest of the library.

**Downloads.** Done with `curl` (redirects followed, retried, an honest user agent
`hopalopter-content-import/1.0`, https only), never executed. Cover images go to the cache
directory outside `content/` (a dry run downloads them too, to hash them; about 1 GB for the
current feeds, once). Audio is downloaded only on apply, into `content/.patreon-staging/`,
checked (MP3 or M4A by its first bytes, size against the feed's length, readable by mutagen) and
only then moved into the season folder. Staged files are named for the feed item, not the number
they are planned to get, so a re-run with a changed plan reuses them correctly. The audio is
moved into place first and `metadata.yaml` is written last, so it never names a file that is
not there; if anything fails the moves are undone. Metadata entries for numbers with no file are
dropped (the build rejects them). `metadata.yaml.bak` is the
previous file. The feed URLs never appear in output or errors (they are replaced by `<url>`).

**Idempotent.** A second apply finds every story already matched, writes nothing and downloads
no audio or images (only the feeds are fetched again). If `metadata.yaml` contains YAML comments
the apply refuses, since rewriting it would drop them.

**Overrides.** `content/patreon-overrides.yaml` (gitignored with the rest of `content/`) resolves
what the importer will not guess. Keys are collection ids; a feed item is named by the key the
report prints (`ch<N>` for chapter N or a "Questions #N", `bonus-<slug>` for a bonus):

```yaml
magic-woods:
  match:                        # feed item -> existing episode id (settles an ambiguity)
    ch128: magic-woods-s3-e25
  ignore: [ch129]               # leave a feed item out altogether
  place:                        # where a new story goes (season, optionally `after` file number)
    ch147: {season: 9, after: 9}   # after: 0, or an existing or planned file number there
```

After an apply run `make content-build` to check the catalog, then `make content-sync`.

## Yoto cards

`make content-yoto` makes one playlist per season in your Yoto library, with the stories in play
order, their titles and the season artwork. You then link each playlist to a blank Make Your Own
card. The script is `scripts/yoto-sync.py`; its tests are `make content-yoto-test`.

Once: create a **public** client at [dashboard.yoto.dev](https://dashboard.yoto.dev/) with the
callback URL `http://127.0.0.1:8787/callback`, put its client id in
`~/.config/hopalopter/yoto-client-id` (or `YOTO_CLIENT_ID`), and run `make yoto-login`. The tokens
are stored in `~/.config/hopalopter/yoto-token.json`; do not share that file.

```
make content-yoto                               # dry run: every season, stories, size, length
make content-yoto SEASON=legends-s12 APPLY=1    # upload one season
make content-yoto SEASON=all APPLY=1            # upload everything new or changed
```

Then, in the Yoto app, open the playlist, choose **Link to a MYO Card** and hold the card to the
phone. The API cannot do this step.

- *Limits.* Yoto allows 100 tracks and 500 MB per card, and 100 MB and 1 hour per track. A larger
  season becomes several playlists, titled "(1 of 2)" and so on. The script counts the
  500 MB in the size Yoto stores (it re-encodes uploads, to about 40 MB per hour), not to the source files.
- *Covers.* Yoto covers are tall and it crops square artwork, so the script sends the whole
  artwork over a blurred copy of itself.
- *Updates.* `content/yoto-cards.json` (gitignored) records each season's playlist. Keep it:
  without it a run makes new playlists. Unchanged playlists are skipped (`FORCE=1` updates them
  anyway), and an update replaces the playlist's stories, title and cover but keeps the icons and
  settings chosen in the app. Audio Yoto already has is not uploaded again.
- *Deleting.* The script never deletes a playlist; it names the ones no season needs any more.

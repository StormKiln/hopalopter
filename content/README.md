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
Per season: `number`, optional `title` (default `Season N`), `description`, `artwork`.
Per episode (optional, under a season's `episodes:` keyed by number): `title`, `description`,
`artwork`. See `metadata.example.yaml`.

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

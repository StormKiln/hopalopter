# DevContent

Local dev audio/catalog for the Debug build. Contents are git-ignored except this file.

Populate it with `make app-devfixture` (a generated, silent library: two collections, the
real Season 1 titles of Legends of Magic Woods, placeholder covers; see
`scripts/make-devcontent.sh`, needs ffmpeg, ImageMagick and uv), or with `make app-devcontent`, which copies `content/` (audio, art and the
generated `catalog.json` from `make content-build`) here. The folder is a
folder-reference resource of the app target; Release excludes it (`EXCLUDED_SOURCE_FILE_NAMES`
in `project.yml`), so Debug builds bundle it and Release builds never do. `DevContentEndpointProvider`
then serves it via file URLs with no key, so the app runs end-to-end without AWS.
Release builds never embed it.

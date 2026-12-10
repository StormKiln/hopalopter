# UITestContent

Tiny silent library (one collection, five 30 s stories; two are the "Doggie" titles voice search finds) for the UI tests (`-UITestFixture`).
Git-ignored except this file; generate it with `make app-uitestfixture` (needs ffmpeg and uv;
`make app-test` does it for you). Debug builds bundle it; Release excludes it.

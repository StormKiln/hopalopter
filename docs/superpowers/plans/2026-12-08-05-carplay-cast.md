# MagicWoodsPlayer Plan 5 — CarPlay & Google Cast Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stories can be cast to Chromecast / Google speakers and played from CarPlay, using the same engine, listeners, places and listen counts as the phone.

**Architecture:** Cast is another `AudioPlayer`: a `CastAudioPlayer` drives a Google Cast remote media client behind a small seam (`RemoteMediaControlling`), and the engine gains a queued `switchPlayer(to:)` that hands the current play-through between local and Cast without a new recorder. A `CastController` adapts the Cast session lifecycle. CarPlay is a `CPTemplateApplicationScene` whose templates are built from pure MWPKit models and act only through `AppContainer`/`AppAudio`.

**Tech Stack:** Google Cast iOS Sender SDK 4.8.x via SPM (`https://github.com/googlecast/google-cast-ios-sdk`, product `GoogleCastDynamic`), Default Media Receiver (`CC1AD845`, no registration); CarPlay framework (audio templates); Terraform (CloudFront CORS).

**Spec:** `docs/superpowers/specs/2026-12-07-magicwoodsplayer-design.md` §5, §7, §9. Carry-forward requirements: issue #5 comments (Plan 3 + Plan 4 final reviews).

## Global Constraints

- Every play/resume/toggle from CarPlay or Cast UI goes through `AppAudio`; a single `isPairing` guard in `AppContainer.play`/`AppAudio.play`/`togglePlayPause` refuses playback while pairing.
- Never play for nobody: CarPlay shows a Listeners tab; with no selection, story rows open the Listeners tab instead of playing.
- Cast media URL is always the CDN URL with `?k=` from `ContentEndpointProvider` at use time (never a local file); artwork URLs likewise. On `onAudioKeyChanged` while casting, reload the current item at the same position.
- Player handover keeps the same `PlaybackRecorder` (same play-through: no extra listen, `finished()` once). Cast position updates feed the engine's normal `.time`/`.ended` events. While casting the local AVPlayer is paused and the audio session deactivated; when the Cast session ends the place is saved (flush) and the local player is loaded paused at that position.
- Cast SDK calls on the main thread only; delegate callbacks hop with `MainActor.assumeIsolated` (or `Task { @MainActor }`); no Cast SDK types cross actors (copy plain values).
- CarPlay template depth ≤ root + 1 pushed template per tab; list sizes respect `CPListTemplate.maximumItemCount`/`maximumSectionCount` at runtime. `CPNowPlayingTemplate.shared` fed by the existing Now Playing controller.
- CarPlay entitlement: `com.apple.developer.carplay-audio` in a **Debug-only** entitlements file for the CarPlay Simulator (ad-hoc signed); Release entitlements gain it only once Apple grants it (documented; `make app-build-release` must keep passing without it).
- Info.plist: `NSBonjourServices` = `_googlecast._tcp`, `_CC1AD845._googlecast._tcp`; `NSLocalNetworkUsageDescription` = "Find speakers and TVs on your Wi-Fi so stories can play on them."; scene manifest with the CarPlay role.
- CDN must serve CORS for the Cast receiver: `Access-Control-Allow-Origin: *`, `Access-Control-Allow-Headers: Range` (ruling R6: Content-Type is unnecessary for GET/HEAD), `Access-Control-Expose-Headers: Content-Range, Content-Length, Accept-Ranges` (CloudFront response headers policy + local CDN).
- Save points for sync: Cast session end and CarPlay disconnect must reach the sync triggers.

## Review Focus

1. Start a story on the phone, connect a Chromecast mid-story → continues on the speaker from the same place; phone shows Cast state; one listen at the end, credited to the current listeners. → Tasks 2–3.
2. Cast session drops (Wi-Fi loss / speaker off) → place saved; phone shows paused at that place; tapping Play resumes locally. → Task 3.
3. CarPlay connects while nobody is selected → Listeners tab first; selecting then playing works; disconnecting CarPlay pauses + saves. → Task 5.
4. Audio key rotates during casting → current story reloads on the speaker at the same place. → Task 2.
5. Story ends on the speaker → next story starts at 0:00 on the speaker (sequential rule). → Task 2.

## File Structure

```
project.yml                                           # GoogleCast SPM package, Info.plist keys, CarPlay scene, Debug entitlements
App/Config/Debug.entitlements                         # com.apple.developer.carplay-audio (simulator only)
Packages/MWPKit/Sources/MWPKit/Playback/PlaybackEngine.swift   # + switchPlayer(to:)
Packages/MWPKit/Sources/MWPKit/Cast/{RemoteMediaControlling,CastAudioPlayer,CastSessionModel}.swift   # SDK-free, tested
Packages/MWPKit/Sources/MWPKit/CarPlay/CarPlayModel.swift                                       # SDK-free sections/rows, tested
App/Sources/Cast/{GoogleCastBridge,CastController,CastButton}.swift   # SDK adapters (thin)
App/Sources/CarPlay/{CarPlaySceneDelegate,CarPlayTemplates}.swift
infra/modules/audio-cdn/main.tf                       # CORS response headers policy
backend/src/mwp/localserver.py                        # CDN CORS headers
```

---

### Task 1: Engine player handover

**Produces:** `PlaybackEngine.switchPlayer(to newPlayer: any AudioPlayer, url: URL?) async` (queued): if a story is loaded: capture position + isPlaying, pause old player, bump generation, load the same episode on the new player at the position (URL from a resolver argument or the engine's resolver), keep the recorder, resume if it was playing. If nothing loaded: just swap. `var activePlayerKind: PlayerKind { .local, .remote }`. A `remoteURLResolver` for remote players: always CDN URL (never local file).
- [ ] Tests with two FakeAudioPlayers: handover mid-story keeps one recorder (listen count 1 at end), position carried, old player's late events ignored, auto-advance on the new player starts next at 0, handover while paused stays paused, handover during a pending start is serialized.
- [ ] Commit `feat(kit): playback player handover`.

### Task 2: Cast audio player (SDK-free core)

**Produces:** `protocol RemoteMediaControlling: AnyObject { @MainActor func load(url: URL, contentType: String, title: String, subtitle: String, artworkURL: URL?, startAt: Double, autoplay: Bool); play(); pause(); seek(to:); var position: Double { get }; var isPlaying: Bool { get }; var onStatus: (@MainActor (RemoteStatus) -> Void)? }` where `RemoteStatus` = `.playing(position), .paused(position), .buffering, .ended, .failed(String)`. `CastAudioPlayer: AudioPlayer` built on it: 1 s position polling while playing → `.time`; `.ended` → `.ended`; content type from episode format (`audio/mp4` for m4a, `audio/mpeg` for mp3); metadata (title, "Collection, season N", artwork URL with key). Audio-key change hook: `reload(url:)` at current position.
- [ ] Tests with a FakeRemoteMedia: event mapping, polling stops when paused/ended, reload keeps position, failure maps to `.failed`.
- [ ] Commit `feat(kit): cast audio player`.

### Task 3: Cast SDK integration & session lifecycle

**Produces:** SPM dependency `GoogleCastDynamic` (pin exact version), Info.plist keys, `GCKCastContext` setup at launch with Default Media Receiver, `GoogleCastBridge: RemoteMediaControlling` (GCKRemoteMediaClient + listener; `GCKMediaInformationBuilder`, `.buffered`, `GCKMediaMetadata(.musicTrack)`), `CastController` (GCKSessionManagerListener): session start/resume → `engine.switchPlayer(to: castPlayer)` + session deactivate; end/suspend → flush + switch back to local (paused at position) + sync save point; `CastButton` (UIViewRepresentable of `GCKUICastButton`, tinted ink) replacing the placeholder on Now Playing; Cast state shown in Now Playing ("Playing on Living Room"). `CastSessionModel` (MWPKit, SDK-free) holds the state machine and is unit-tested; the bridge stays thin.
- [ ] Tests: CastSessionModel transitions (start → switch to remote; end → flush + switch to local paused; resume after app relaunch; key change → reload). `make app-build app-build-release app-test` pass; screenshot of Now Playing with the real Cast button.
- [ ] Manual device check documented in the report (needs a Chromecast + deployed CDN; not possible in CI).
- [ ] Commit `feat(app): google cast`.

### Task 4: CDN CORS for Cast

**Produces:** CloudFront custom response headers policy with the CORS headers above (replacing Managed-SimpleCORS on audio + catalog behaviours; keep OPTIONS allowed for preflight with Range); local CDN serves the same headers and answers OPTIONS 204. Update `docs/sync-wire-contract.md`/infra README.
- [ ] Tests: `make infra-validate infra-test`; pytest for local CDN CORS + OPTIONS.
- [ ] Commit `feat(infra): CORS for cast receivers`.

### Task 5: CarPlay

**Produces:** Scene manifest (`CPTemplateApplicationSceneSessionRoleApplication`, delegate `CarPlaySceneDelegate`), Debug entitlements file, `CarPlayModel` (MWPKit, SDK-free): Continue section (continue item + up next ≤ 6), Stories (collections → one pushed list with season sections and story rows: title, "Story N · 12 min"… use "Story N, 12 min"), Listeners (rows with checkmark state; "Listen with Ivy and Theo" summary), all capped by max counts; `CarPlayTemplates` building `CPTabBarTemplate` [Continue, Stories, Listeners] with SF Symbols; row handlers call `AppAudio.play` (guarded) or switch to Listeners when nobody selected; `CPNowPlayingTemplate.shared` pushed after starting; updates on model/engine changes; CarPlay disconnect → pause + flush + sync save point.
- [ ] Tests: CarPlayModel (sections, caps, empty states, no-listener routing decision). Run the app in the CarPlay Simulator (Xcode I/O → External Displays → CarPlay) if the ad-hoc-signed entitlement is honoured; screenshot `carplay-continue.png`, `carplay-stories.png`, `carplay-listeners.png`. If the simulator refuses without the Apple-granted entitlement, document it and rely on tests.
- [ ] Commit `feat(app): carplay`.

---

**Done when:** all Make targets pass (core/kit/backend tests, lints, app-build, app-build-release, app-test, infra-validate/test), PR merged. Real-device Cast + CarPlay verification happens in Plan 6 with credentials.

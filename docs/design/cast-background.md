# Cast across a long lock (#149, #101): design

Status: revision 4 · 2026-12-22 · Refs #149 (follows #101 and PR #150)

| Phase | State |
|---|---|
| 0a, 0b runs and the Spotify check | The diagnostics are in the app (#155). No results are recorded on #149 yet |
| 1. Resume-first wake (B) | Shipped in #159 (TestFlight builds 52 and 53), **not yet confirmed on a device**. It differs from the plan: see "Phase 1 as built" |
| 2. Spike | Proposed. Not started |
| 3-6. Receiver, relay, app and extension, device verification | Proposed. They depend on the spike and on the open questions below. **Not approved work** |

Until a later phase ships, the lock screen and CarPlay are not expected to control the speaker after a long lock (owner decision 2 is not met).

Changes in revision 4: the status above, "Phase 1 as built", and the task list. "Context" and "Q1" describe the app as it was on 2026-12-16, before #159.

Changes in revision 3, following the owner's decisions of 2026-12-16:

- The silent-audio keep-alive (former option K) is **rejected outright**.
- Lock-screen and CarPlay control while the phone is locked is **required**, including while the speaker is paused, until casting ends.
- The design is now built around how Spotify gets this: the speaker runs the app's own receiver, the cloud holds the playback state, and the phone is a remote. Apple's sanctioned form of that remote, on iOS 27, is the Now Playing framework's remote media sessions.

Sources checked on 2026-12-16:

- **Google Cast**
  - iOS sender SDK **4.8.6** (pinned in `App/Package.resolved`; the latest per the release notes, 2026-07-27).
    - Headers: `GCKCastOptions.h`, `GCKSessionManager.h`, `GCKCommon.h`, `GCKRemoteMediaClient.h`, `GCKUICastContainerViewController.h`, `GCKLogger.h`.
    - Binary (`strings`, `otool -hv`): no `MPRemoteCommandCenter`, `MPNowPlayingInfoCenter` or `AVAudioSession` references. It uses `AVCustomRoutingController` and `beginBackgroundTask…`, and is flagged `APP_EXTENSION_SAFE`.
  - Docs: the iOS integration guide; the `GCKCastOptions` reference; the sender design checklist ("Resumes cast": Required; "Lock screen": "Required (Android only)").
  - Web Receiver docs: `CastReceiverOptions` (`maxInactivity`, default 10 s; `disableIdleTimeout`), "Add core features" (custom namespaces, `sendCustomMessage`, 64 KB limit).
  - "Registration" (the $5 one-time fee; Custom Receiver by URL; test devices by serial number, "Ready for Testing" after about 15 min; "Publishing the application makes it available to all Cast devices"; HTTPS required once published).
  - The release notes (4.6.1, 4.7.0, 4.8.x).
- **Google's sample** `googlecast/CastVideos-ios` (`AppDelegate.swift`, `Info.plist`).
- **Spotify**
  - Official: "Connect Basics" (commercial hardware): "The phone continues to work as a remote control"; the device's state is shared "among all Connect-enabled devices".
  - Unofficial, open source: `spotifywebapipython` (`SpotifyConnectZeroconfCastController`: Spotify's Cast app id `CC32E753`, namespace `urn:x-cast:com.spotify.chromecast.secure.v1`, messages `getInfo` / `addUser` / `transferSuccess`), the Home Assistant `spotcast` component, and `librespot` / `spotcontrol` (the Connect-state "dealer" WebSocket, `connect-state/v1` endpoints).
  - Community reports.
  - No Spotify engineering talk or blog on its iOS lock-screen behaviour was found.
- **Pocket Casts iOS** (open source): `GoogleCastManager.swift`, `PlaybackManager.swift`, issue #57.
- **Apple**
  - The **Now Playing** framework (iOS 27.0+): the overview, `RemoteMediaSession`, `RemoteMediaSessionExtension`, `requestToBecomeSystemPrimary()`, "Publishing remote media sessions". WWDC26 session 312 "Meet the Now Playing framework" (via its published notes). Forum thread 847394 (a push-to-start session not appearing).
  - MediaPlayer: "Handling external player events notifications", `MPRemoteCommandCenter`.
  - AVRouting.
  - "Configuring background execution modes", and the retired "Background Execution" guide (2017).
  - App Store Review Guideline 2.5.4.
  - Forum thread 760485 (an Apple engineer, Aug 2024).
- **This repo:** `origin/main` 059aa66; `docs/testing/cast.md`; `docs/release.md`; `infra/` (API Gateway HTTP API + one Lambda with reserved concurrency 1 + DynamoDB + CloudFront); `backend/src/mwp/auth.py` (device tokens stored as SHA-256 hashes, `FAMILY#`/`DEVICE#` items).

## Problem and goals

On a real phone and a Google speaker, the owner casts a story, locks the phone and opens the app about 15 minutes later. By then the story has ended on the speaker, and its queue may have moved on to the next one. The app shows Play, not the speaker's state, even after more than 60 s. Tapping Play plays the story on the phone while the speaker is (or was) playing. PR #150 was tested only against fakes and did not fix this (#149, build 49).

**Success criteria (the owner's bar: "like Spotify, consistently"):**

1. **Wake.** After 20 minutes or more away, the app shows at once that it is still casting and where it is in the story. The speaker's real state is confirmed within p50 2 s and p95 5 s.
2. **In the app,** Pause, Play, Next, Previous and seek act on the speaker.
3. **Lock screen, Control Center and CarPlay while locked** act on the speaker with Pause, Play, Next and Previous. This holds at any point in a long lock, and **while the speaker is paused, until casting ends**. Target: the speaker follows in ≤ 1 s typically, ≤ 3 s at worst.
4. **Unconfirmed Play.** "Lost connection to <speaker>" with **Reconnect** and **Play on this phone**. The app never plays on the phone by itself. A held command that times out is dropped.
5. **Never touch another sender's media.**
6. **No hacks.** No silent or inaudible audio to keep the app alive, and no misuse of background modes.

**Non-goals.** Multi-room groups. Starting a cast without the phone (by voice, from the speaker).

## Context: what exists today

- **Background mode.** `UIBackgroundModes` = `audio`. While casting, the playback session is handed back to other apps (`App/Sources/AppContainer.swift:405` → `Packages/MWPKit/Sources/MWPKit/System/AudioSessionController.swift:189-209`). Only a silent `.ambient` volume watch runs, and only in the foreground (`Packages/MWPKit/Sources/MWPKit/Cast/CastVolumeModel.swift:122`).
- **Cast setup** (`App/Sources/Cast/CastController.swift:21-42`):
  - Default Media Receiver (DMR).
  - `suspendSessionsWhenBackgrounded = false` (`:30`).
  - `relaunchIfRunning: false` (`:39`).
  - `GCKLogger` off: media URLs carry the audio key.
- **Receiver queue.** Up to 50 stories (`Packages/MWPKit/Sources/MWPKit/Cast/RemoteQueue.swift`), each tagged with a nonce (`RemoteSessionGate.carriesOurNonce`).
- **Lock screen.** `NowPlayingController` publishes `MPNowPlayingInfoCenter` info and handles `MPRemoteCommandCenter`. No line logs a command.
- **Wake path.** `CastSessionModel.foregrounded()` (`:643-662`), with PR #150's sighting and status-text gate (`:674-772`).
- **Backend.**
  - API Gateway HTTP API (throttle 10 rps, burst 20).
  - **One Lambda with reserved concurrency 1**, because the change feed relies on serialized writers (`infra/README.md`, `infra/modules/sync-api/main.tf:144`).
  - One DynamoDB table: `FAMILY#{fid}` / `DEVICE#{did}`; `TOKEN#{sha256}` → family and device.
  - The audio CDN on CloudFront, with per-family keys checked at the edge.
- **Distribution.** Internal TestFlight (no beta review).
- **Diagnostics.** Phase 0b is in progress on `feat/cast-diag`.

## Q1. What happens when the phone locks while casting

Unchanged from revisions 1 and 2. In short:

1. The playback session is inactive, and `.ambient` is released when the app goes to the background. *(Verified: code.)*
2. iOS suspends the app: background audio keeps an app running only while "playing audio… if recording or playback stops, the system suspends the app". *(The rule is verified; for this app it is likely, and Phase 0 confirms it.)*
3. Under `NO`, the SDK isn't told. The header reserves `NO` for apps "able to maintain network connections indefinitely while in the background". *(Verified.)*
4. The receiver drops the silent phone after `maxInactivity` (10 s) and plays on. *(Docs.)*
5. On wake, the SDK holds a dead socket, and what it reports is unknown. The app lands in a stale `.connected` state, or in `.idle`, where PR #150's gate sends Play to the phone. This matches the field report.
6. Lock-screen commands during the lock go to a suspended app with a dead socket. The lock-screen player itself probably disappears: an Apple engineer wrote, "The audio hardware needs to be engaged for the `MPNowPlayingInfoCenter` to be populated". Pocket Casts, built the same way, has no reliable lock-screen controls while casting (its issue #57). *(Likely.)*

**What this means.** No compliant design keeps the phone's Cast socket alive through a long lock: that would need playing audio, which is the rejected hack. So, like Spotify, **the phone must not need to stay connected.**

## Q2. How Spotify does it: evidence, and what is still unknown

**On the speaker (strong evidence, unofficial).**

- Spotify does not use the Default Media Receiver. Its phone app launches **Spotify's own Cast receiver app** (`CC32E753`) on the Google speaker. It then talks to it on a private namespace (`urn:x-cast:com.spotify.chromecast.secure.v1`):
  - `getInfo` reads the device's identity;
  - `addUser` hands over the user's encrypted credentials blob, the same shape as Spotify's documented ZeroConf `addUser` (`userName`, `blob`, `clientKey`, `loginId`);
  - `transferSuccess` follows.
- From then on, **the speaker is a Spotify Connect device**: it streams from Spotify and holds a connection to Spotify's cloud. Sources: `spotifywebapipython`, `spotcast`.
- Spotify's own docs: with Connect, "The phone continues to work as a remote control", and the playback state is shared "among all Connect-enabled devices".
- The open-source Connect clients describe the cloud side. A "dealer" WebSocket pushes "Connect State cluster updates", and devices publish their state through `connect-state/v1/devices/…`.
- **What this means:** the authoritative state lives in Spotify's cloud, written by the speaker. Any phone can show it and control it through the cloud, whether or not that phone was connected while it slept.

**On the phone: how Spotify's iOS app gets lock-screen and CarPlay controls (unknown, to be measured).**

- **Before iOS 27, it probably engaged the audio hardware.** Apple says MediaPlayer's lock-screen info needs "the audio hardware… engaged". Pocket Casts #57 (2022, iOS 15) reports that Spotify's lock-screen controls work while casting. A community report says a Connect session started from an iPhone stops "if another app on the iPhone begins using audio" (not from an iPad), which looks like an interruptible audio session held on the phone. That is the same technique the owner rejected. *(Inferred, but the inferences agree.)*
- **On iOS 27 there is a sanctioned way to do exactly this:** remote media sessions (Q3). Whether Spotify has adopted them is **unknown**. The empirical check below tells which: process kept running versus suspended, and an extension process launched by a lock-screen tap.
- **An honest caveat for the owner:** "what Spotify does" may still be the audio-session technique. The design below does not depend on the answer. It copies Spotify's *architecture* (own receiver, cloud state, phone as a remote) and uses Apple's sanctioned remote-session API for the lock screen.

**Empirical check: what Spotify does on this phone (about 30 min, no build).**

1. Plug the phone in; start the capture:

   ```sh
   idevicesyslog --no-colors -o ~/Desktop/spotify.log
   ```

2. Open Spotify. Get the names of its processes:

   ```sh
   idevicesyslog pidlist | grep -i spotify
   ```

3. In Spotify, cast to the Google speaker ("Devices" → the speaker). Write down the time, then lock the phone.
4. **At 2, 5 and 20 minutes:** wake the screen without unlocking. Note whether Spotify's lock-screen player is shown. Tap **Pause**, then **Play**, then **Next**, noting the time of each tap and the speaker's reaction. After the 20-minute taps, run `idevicesyslog pidlist | grep -i spotify` again: a new process with an extension-like name means a remote-session extension.
5. **Interference test** (after step 4): with the speaker playing from Spotify, play a video with sound in Photos on the phone for 10 s. Does the speaker pause? Does the lock screen switch to Photos?
6. Stop the capture, then filter:

   ```sh
   grep -i -E 'runningboardd.*spotify' ~/Desktop/spotify.log > ~/Desktop/spotify-rb.log
   grep -i -E '(audiomxd|mediaserverd|mediaremoted).*spotify|spotify.*(audio ?session|nowplaying|remote-media|extension)' ~/Desktop/spotify.log > ~/Desktop/spotify-media.log
   ```

7. **How to read it:**

   | Observation | Spotify does |
   |---|---|
   | `runningboardd` never suspends Spotify while it casts; audio-server lines show an active session for it; the video in step 5 pauses the speaker | Keeps an audio session engaged (the rejected technique) |
   | Spotify is suspended within about 30 s of the lock; each lock-screen tap starts a Spotify extension process (step 4) and the speaker reacts | iOS 27 remote media session (the design below) |
   | Spotify is suspended, but each tap resumes the main app briefly | Wake on command (would mean MediaPlayer info survives without engaged audio, contrary to the forum answer) |

## Q3. Apple's sanctioned remote: iOS 27 remote media sessions

- **What it is.** "A remote session represents media playback happening on an external device such as a speaker, streaming stick, or smart TV… the framework makes the external device's playback available for display on the Lock Screen and Control Center. Your app extension handles any commands the system routes back to the device."
  - The extension point is `com.apple.nowplaying.remote-media`; the type is a `RemoteMediaSessionExtension`.
  - The app starts sessions with `RemoteMediaSession.start(attributes:)` and updates them with `update(_:)`.
  - `requestToBecomeSystemPrimary()` puts the session on the lock screen. It works only while the app "is in the foreground", which suits us: the app is in front when the user casts.
  - **While the app isn't running, a server keeps the session current with APNs pushes** (`apns-push-type: nowplaying`, topic `<bundle id>.push-type.nowplaying`). The pushes go to each session's update token, which the extension observes and sends to the server. Each push carries an `event` (`start`, `update` or `end`) and the attributes.
  - Apple's intended flow (WWDC26 312): "speaker → server → APNs push → the system launches your app extension with the updated state". Commands run the other way: extension → server → device.
- **Availability.** iOS 27.0+, which is our deployment target.
- **Risk.**
  - The framework is about three months old.
  - Forum 847394 reports a push-to-start session that never appears without opening the app. We start sessions from the app, so this matters less, but it is a sign of rough edges.
  - **CarPlay support for remote sessions is not documented.** The framework overview lists CarPlay for its Now Playing interface; the remote-session article names only the Lock Screen and Control Center.
  - The framework warns against mixing itself with MediaPlayer *for local playback*. We would keep MediaPlayer for local playback and use the framework only for remote sessions; whether that coexists cleanly is to be checked in the spike.
- **App Store risk: low.** It is Apple's API for exactly this case.
- **The Cast SDK gives nothing here** (no lock-screen integration on iOS; the checklist marks it Android only).

## Options considered

| | **W.** Wake on command (today + B) | **R-local.** Remote session; the extension talks to the speaker over Cast | **S.** Spotify-like: own receiver + our cloud + remote session (recommended) | **D-only.** Own receiver, no cloud |
|---|---|---|---|---|
| Lock screen / Control Center while locked | Probably not (no engaged audio; dead socket) | Yes, *if* the Cast SDK works in the extension (unknown) | Yes (Apple's intended flow) | No (same as W) |
| State current while locked (the speaker moves on, or is paused by voice) | No | No: stale until the next command or wake | Yes: the receiver reports and the backend pushes | No |
| CarPlay while locked | No | Unknown | Unknown for remote sessions. Spike; fallback below | No |
| Wake (requirement 1) | Via SDK resume | Via SDK resume | Instant from the backend; the SDK resumes alongside | Via SDK resume |
| "Is it ours?" | Nonce + DMR guesswork | Same | Unambiguous: our receiver app id plus session id | Unambiguous |
| App Store risk | None | Low | Low | None |
| Battery | Best | Good | Good (the phone stays suspended; pushes are cheap) | Best |
| New moving parts | — | Extension | Receiver (static web app), relay Lambda + WebSocket API, APNs sender, extension | Receiver |
| Effort | Small | Medium (unknown feasibility) | About 3-5 weeks in total (phases below) | 1 week |
| AWS cost | 0 | 0 | Under $1/month at family scale (below) | ~0 |
| Meets the bar | No | Partly | Yes, if the spike passes | No |

**Rejected:**

- **K (silent audio keep-alive):** the owner's decision, and App Store guideline 2.5.4.
- **Background tasks:** about 30 s only.
- **AVRouting:** it is route-picker integration and keeps nothing alive.

## Decision

**Build S, the Spotify-like architecture, in phases, gated by a small spike of the biggest unknown first.** Until it lands, ship the resume-first wake model (B) on the current DMR path, because the wake must be fixed regardless and B stays as S's in-app fallback.

**Why S.**

- It is the only option that keeps the lock screen correct while the phone sleeps: right story, paused or playing, controls that work.
- It never needs the phone to stay connected, and it uses only sanctioned APIs.
- It mirrors what makes Spotify consistent: an authority outside the phone that the speaker writes to, and every remote reads from.

**What we give up.**

- **Lock-screen control needs internet** on both the phone and the speaker. The speaker already needs it to stream from our CDN.
- **The backend becomes part of playback control** (availability matters).
- **An Apple Push Notifications key and a Google Cast developer registration** (the owner's accounts).
- **Weeks of work instead of days.**

**What would change it:**

- **Spike part A: the system never shows the session, or never launches the extension for commands, while the app is suspended.** S's lock-screen half fails. File feedback with Apple; ship B (+ W) and revisit at iOS 27.x.
- **The spike shows the extension can drive the speaker locally through the Cast SDK within 1 s.** The command path can skip the cloud on the same Wi-Fi: S keeps the cloud for *state* only, a smaller backend.
- **Spike part C: remote sessions don't appear in CarPlay.** CarPlay uses the app's own CarPlay scene with backend commands (below), not the lock-screen path.

## Design: the Spotify-like architecture (S)

### Components

1. **Our Cast Web Receiver** (CAF Web Receiver SDK).
   - A static page on our CloudFront, served from a separate path/origin from the audio bucket, and registered as a Custom Receiver.
   - It behaves like the DMR for loads, queues and status (the sender's `GCKRemoteMediaClient` code is unchanged), and adds:
     - **State reporting.** On every player state change, item change and seek, and every 15 s while playing, it POSTs `{sessionId, state, itemIndex, episodeId, position, at, queueVersion}` to the backend with its **cast token**. It sends no URLs.
     - **Command channel.** A WebSocket to the backend (API Gateway WebSocket API), authenticated with the cast token. It executes `play`, `pause`, `next`, `previous` and `seek` through `PlayerManager`, then reports the new state. If the WebSocket drops: exponential backoff; commands older than 10 s are discarded by the backend.
     - **Lifetime: "controllable while paused, until casting ends".** We own the receiver, so its idle and pause timeouts are ours to set. Its paused lifetime is a product setting (proposed: until the user stops casting, or 2 h paused, whichever comes first). The CAF idle-timeout options for paused media must be confirmed in Phase 3 (unknown: `disableIdleTimeout` is documented "for non-media apps"). On shutdown (`SHUTDOWN` / `STOPPED` events) it reports `ended`. The backend also ends a session after 60 s without a report.
     - **Safety.** It plays only URLs on our CDN host (anything else is rejected at load), and logs no URLs.
2. **Cast relay in the backend** (new Terraform module `cast-relay`).
   - A **separate Lambda** (not the sync Lambda: that one is serialized at reserved concurrency 1 for the change feed), behind:
     - HTTP routes on the existing API: `POST /v1/cast/sessions` (mint), `POST /v1/cast/sessions/{sid}/state` (receiver), `POST /v1/cast/sessions/{sid}/commands` (phone or extension), `GET /v1/cast/sessions/current` (phone wake), `POST /v1/cast/sessions/{sid}/push-token` (extension);
     - a **WebSocket API** (`$connect` with the cast token, `$disconnect`).
   - Items in the existing table, with no `seq`, so they stay out of the change feed:
     - `FAMILY#{fid} / CAST#{sid}`: state, owner device, update push token, WebSocket connection id, `expiresAt`;
     - `CASTTOKEN#{sha256} / TOKEN`: `fid`, `sid`, `expiresAtMs`.
   - **The APNs sender:** a token-based `.p8` key in SSM SecureString, HTTP/2 to APNs, `apns-push-type: nowplaying`. It pushes `update` on every reported state change (coalesced to at most 1 per second) and `end` on end.
3. **The app**, which keeps the Cast SDK for discovery and starting sessions.
   - **Start.** On `didStart`, the app mints a cast session (`POST /v1/cast/sessions`). Using the device token, it gets `{sid, castToken}`, then sends them to the receiver on a custom namespace, `urn:x-cast:<reverse-dns>.mwp.v1` (`{type: "bind", sid, castToken, apiBase}`). Then it starts the `RemoteMediaSession` with attributes `{id: sid, …}` and calls `requestToBecomeSystemPrimary()` (it is in the foreground at that moment).
   - **In the app,** commands still go over the live SDK session when it is connected (lowest latency). Otherwise they go through `POST …/commands`.
   - **On wake,** `GET /v1/cast/sessions/current` gives the speaker's state within one round-trip. The SDK resume runs alongside it for in-app control. The "Lost connection" notice appears only when the backend says the session has ended or is unknown *and* the SDK can't resume.
4. **The Now Playing extension** (new target, `com.apple.nowplaying.remote-media`).
   - It shares the attributes type with the app, reads the device token and API base from a **shared keychain access group**, and registers its session update token with the backend.
   - `commands` map to `POST …/commands`. `devices` reports the speaker, with `absoluteVolume` mapped to a `volume` command.
   - `content` and `playbackSnapshot` come from the pushed attributes: story title, collection and artwork. The artwork is fetched from our CDN *without* the audio key; if the artwork path is keyed, it is sent in the push as a small image URL that needs no key.

### Data flow

```
Cast start (app in front):  app --SDK--> speaker launches our receiver, loads queue (as today)
                            app --HTTPS--> backend: mint {sid, castToken}
                            app --Cast namespace--> receiver: bind(sid, castToken)
                            app: RemoteMediaSession.start + requestToBecomeSystemPrimary
State while locked:         receiver --HTTPS--> backend --APNs nowplaying--> extension.update -> lock screen
Lock-screen Pause:          system -> extension command --HTTPS--> backend --WebSocket--> receiver
                            receiver --state--> backend --APNs--> extension (lock screen shows paused)
Wake:                       app --HTTPS--> backend: current state (instant); SDK resumes alongside
End:                        receiver ended / user Stop --> backend --APNs end--> session removed
```

### CarPlay

- If spike part C shows remote sessions in CarPlay, they work as on the lock screen.
- Otherwise, the app's existing CarPlay scene (`CarPlaySceneDelegate`) shows the backend state and sends commands through the relay. While its scene is on the car's screen the app is running (to verify). With the car on another app, our app is suspended, and CarPlay control waits until our scene is opened.
- Casting to a home speaker from a car needs the car within the speaker's Wi-Fi.

### What we keep from the DMR path

- `GCKRemoteMediaClient` loading and the queue (`RemoteQueue`), `CastAudioPlayer`, the nonce, volume, and the sender UI and model.
- B's wake model, with the backend as the first source of provisional state.
- The "never touch another sender" rules: our app id makes "ours" exact.

What changes:

- The discovery criteria and launch app id go to ours. `NSBonjourServices` adds `_<APPID>._googlecast._tcp`.
- The sighting and status-text gate is deleted, as planned.
- **A build switch selects DMR or our receiver.** DMR stays for rollback, and for when the backend or our receiver is unavailable (a load of our receiver that fails falls back to DMR, without lock-screen control).

### Interfaces (contract-first)

- **`docs/cast-relay-contract.md`** (new, written before the code). Every route, the JSON schemas, the error format (the backend's existing format), and the version prefix `/v1`. Also the WebSocket message schemas: `cmd {id, sid, kind, args, issuedAt}` and `ack {id}`. Also the APNs payload, using Apple's documented `aps.event` / `aps.attributes` shape.
- **The attributes type,** versioned (`schemaVersion`) and shared by the app, the extension and the backend fixtures.

## Security

- **Threat model.**
  - **The receiver runs on a speaker we don't control,** reachable by anyone on that Wi-Fi.
  - **The receiver page is public.** Anyone can launch it on their own speaker with our app id.
  - **Senders are untrusted.** Other family members, guests, or other apps may control the speaker.
  - **The extension** runs as a separate process on the phone.
- **Per-family isolation.** A command, a mint, or a state read is authorized by the device token (existing `TOKEN#` lookup), which gives its family. A cast session record lives under `FAMILY#{fid}`, and is reachable only by that family's devices and by that session's cast token.
- **Cast token.**
  - 256-bit random, stored only as its SHA-256.
  - Scoped to one `sid`: it may report state and hold the command socket for that session, and nothing else (no family data, no keys, no other sessions).
  - Its TTL is the receiver's maximum lifetime (proposed 12 h). It is revoked on end.
  - It reaches the receiver over the Cast channel (TLS between phone and speaker).
  - A stolen token lets an attacker forge lock-screen state for one session, or receive its commands, until expiry. It gives no access to audio or family data.
- **Audio keys.** The receiver gets exactly what the DMR gets today: the keyed media URLs in the load request. Nothing more. The receiver never logs URLs, never sends them to the backend, and plays only our CDN host. State reports carry episode ids and positions only.
- **APNs.**
  - A token-based key in SSM SecureString, readable only by the relay Lambda's role.
  - Push tokens are stored per session and deleted at end.
  - Pushes carry titles and positions, never URLs or keys. Titles are catalogue data, already on the lock screen.
- **The extension** reads the device token from the shared keychain group, with access limited to the app and the extension.
- **Abuse.** Per-device rate limits on commands (for example, 5 per second, burst 10). The API Gateway throttles stay. Command ids make retries idempotent.
- **"Never touch another sender."** Commands are delivered only to *our* receiver session. If another app takes the speaker, our receiver shuts down, the session ends, and no command can reach the other app.

## Cost

**AWS, at family scale.** Estimate: 3 families, about 2 h of casting a night, us-east-1 list prices, unverified against the pricing API:

| Item | Usage | Cost |
|---|---|---|
| WebSocket connection-minutes ($0.25/M) | about 11k/month | about $0.003 |
| WebSocket messages ($1/M) | well under 0.1M | about $0.10 at most |
| Lambda | about 50k invocations | within the free tier, or cents |
| DynamoDB on-demand writes | about 100k/month | about $0.13 |
| APNs | — | free |
| CloudFront (receiver page) | — | negligible |

Total: **under $1/month**.

**One-off costs.**

- Google Cast developer registration: **$5**.
- Registering test devices: the family speaker's serial numbers, about 15 min each.
- Publishing the receiver so all devices can use it.

**Effort** (one engineer, with reviews):

| Phase | Effort |
|---|---|
| Spike | 2-3 days |
| Receiver | 4-5 days |
| Relay, Terraform and APNs | 5-6 days |
| App and extension | 5-6 days |
| Device testing and docs | 3 days |
| **Total** | **about 4 weeks** |

## Failure modes

| Failure | Effect | Fail-safe |
|---|---|---|
| Backend down, or the phone offline | Lock-screen commands fail; the lock-screen state freezes | The extension returns a failure (the system shows it). The speaker keeps playing. In the app, the SDK path still works on Wi-Fi |
| The speaker's WebSocket drops | Commands are queued, and expire after 10 s | The receiver reconnects with backoff. State reports go over HTTPS independently |
| An APNs push is delayed or throttled | The lock screen lags | Its progress still advances from the snapshot's timestamp. A command or a wake refreshes it |
| Our receiver fails to load | No lock-screen control | Fall back to the DMR. The app behaves as B + W, and says so in Now Playing |
| Another sender takes the speaker | Our session ends (no report, or `ended`) | The backend pushes `end` after 60 s at most. No command reaches the other app |
| The cast token leaks | Forged state, or commands intercepted for one session | Scoped, hashed, expiring, revoked at end |
| Remote sessions are buggy on some iOS 27.x | The lock screen misbehaves | Feature switch: keep the app path (B + backend wake) and file feedback |
| The paused receiver hits a platform timeout | The session ends while paused | Our receiver sets its own paused lifetime. To confirm in Phase 3 |

## Phases

0. **Diagnose.** (The diagnostics build is done; the device runs are not.)
   - 0a on the current build, with lock-screen taps at 5 and 20 minutes (this tests W).
   - The Spotify empirical check (Q2).
   - 0b diagnostics runs with the setting `NO` and `YES`.
   - (The keep-alive switch and the battery run are dropped.)
1. **Ship B on the DMR path.** (Shipped in #159; the last point below was not done, see "Phase 1 as built".)
   - Resume-first wake model.
   - "Lost connection" with Reconnect / Play on this phone.
   - Held commands are dropped.
   - The sighting and status-text gate is deleted.

   This fixes #149's wake and the play-on-phone bug quickly, whatever S's spike shows.
2. **Spike (2-3 days, throwaway branch): can an iOS 27 remote session show and control our cast from the lock screen with the app suspended?** It needs no receiver and no backend.
   - **A. Lock screen and extension launch.**
     - The app casts to the DMR as today, then starts a `RemoteMediaSession` with static attributes and calls `requestToBecomeSystemPrimary()`. Lock the phone.
     - Check: is the session on the lock screen at 1, 5 and 20 minutes?
     - Check: does a Pause tap launch the extension, judged by an `os_log` line from the extension process captured with `idevicesyslog`, while `runningboardd` shows the main app suspended? How long from tap to the extension's log line?
   - **B. Local command (bonus).** In the extension's Pause handler, try the Cast SDK, which the binary flags extension-safe: discover the speaker, join our session using the app-group session and device ids, and send pause. Check whether it works, its latency, and whether a Local Network prompt appears.
   - **C. Push update while suspended.** From the Mac, send an APNs `nowplaying` `update` (a sandbox push with a test `.p8` key, sent by a small script; no backend) to the session's update token with a new title and a paused state. Check: does the lock screen change while the app stays suspended?
   - **D. CarPlay.** Is the session visible and controllable in the CarPlay simulator (Xcode's CarPlay window) and in the car?
   - **E. Coexistence.** After the cast ends and a local story plays (MediaPlayer path), are the local lock-screen controls correct?
   - Output: a go/no-go note on #149 with timings.
3. **Receiver** (if the spike is go).
   - CAF receiver with DMR parity, state reporting, the WebSocket command channel, the paused lifetime and the CDN-only rule.
   - Register it (the owner's Google account), add the family speakers as test devices, publish.
   - A build switch selects DMR or ours.
4. **Relay** (Terraform module `cast-relay`, a separate Lambda, the WebSocket API, the APNs key in SSM, the contract document first).
5. **App and extension.**
   - Mint, bind, start or update the remote session, and route commands through the relay when the SDK is not connected.
   - Wake from the backend.
   - CarPlay through the relay if spike D says no.
6. **Device verification** (`docs/testing/cast.md` rewritten).
   - Three 20-minute locks with lock-screen Pause, Play and Next at 5 and 20 minutes, while playing and while paused (paused at least 30 min).
   - CarPlay, Wi-Fi loss, backend outage (fallback), another sender taking over.
   - Close #149 after these pass.

## Design: B, the resume-first wake model (phase 1; stays as the fallback in S)

1. **At once: provisional state.**
   - In S, it comes from `GET /v1/cast/sessions/current` (the backend's state).
   - In phase 1, it comes from the persisted snapshot, projected forward through the queue durations.
   - Taps are held.
2. **SDK connected:** `requestStatus`, deadline T1 = 3 s. If silent, `suspendSessionWithReason:.networkError` makes the SDK reconnect.
3. **SDK resuming:** wait up to T2 = 12 s for `didResume` and the first status.
4. **First status:**
   - ours: follow, and run the held command if it still applies;
   - not ours: detach without ending;
   - nothing loaded, or ended: "<device> stopped."
5. **Ended, failed, or T2 elapsed** (and in S, the backend says ended or unknown): "Lost connection to <speaker>" with Reconnect / Play on this phone. Held commands are dropped, and the notice says so. Never auto-play on the phone.
6. **Reconnect** is consent: `startSession`, then the nonce or app-id rule, with a confirmation if the speaker is busy with media that isn't ours.

**Lock-screen and CarPlay commands in phase 1** (no S yet): take a background task, and follow steps 2 to 5 with a 3 s hold. If the speaker can't be reached, drop the command and show the notice at the next wake. Never play on the phone.

**Deleted:** `wakeVerdict`, `rejoinOnWake`'s automatic join, status-text recording, `rescanSpeakers` / `rescanFinished`, and "Play plays on the phone when unsure".

### Phase 1 as built (#159)

What the app does now. `docs/testing/cast.md` 8a, 8c and 8d are the device checks.

- **On wake,** a connected speaker is asked for its status and has 3 s to answer. If it doesn't, the SDK is told to drop the connection and reconnect, and the app says "Reconnecting to <speaker>" for up to 12 s.
- **Ours:** the phone follows it, on whatever story it has reached. **Not ours:** the app stops following and sends it nothing. **Can't tell:** the notice has "Reconnect to <speaker>" and "Play on this phone".
- **Play, Next or a story** tapped meanwhile waits up to 8 s, then asks the same two things. With the phone locked it is dropped. It never starts the phone unasked, except as listed below.

It differs from the plan above:

- **The automatic join stays,** with `wakeVerdict`, the status-text record and the rescan. It joins on its own only when the speaker's status text is the one recorded while casting, or the same text with the title of a later story of the queue. Anything else asks.
- **No projected place on the first frame.** The app shows the last known place until the speaker answers.
- **No background task for lock-screen commands.** They wait up to 8 s, not 3 s, if iOS lets the app run at all.
- **CarPlay:** when the speaker can't be reached, Play in the car plays in the car.
- **Kid mode:** the question offers only "Play on this phone" and "Not now", so a child can't take a speaker over.
- **Play still reaches the phone without a question** after a relaunch in which the SDK says nothing for 5 s, and five minutes after a loss with the app open.

Not confirmed on a device: that the SDK reconnects by itself after `suspendSession`, and that the speaker's status text contains the story's title.

## Performance and operations

- **Budgets.**
  - Wake: state on the first frame (from the backend in S); confirmed p50 ≤ 2 s.
  - Lock-screen command to the speaker following: ≤ 1 s typically, ≤ 3 s at worst. That is extension launch, plus HTTPS to the relay, plus a WebSocket push, to be measured in the spike and in phase 6.
  - Lock-screen state after a change on the speaker: ≤ 5 s (APNs is best-effort).
- **Observability.**
  - 0b's `cast-diag` lines stay.
  - The extension logs `MagicWoods`/`nowplaying-ext` lines (command kind, outcome, ms).
  - The relay logs per-route latency and outcomes in CloudWatch, without tokens or URLs, plus a CloudWatch alarm on relay 5xx.
- **Rollout.** Internal TestFlight with the receiver switch on for the family, DMR available as a fallback.
- **Rollback.** Switch to DMR (the app then runs B + W). The relay can stay deployed unused. No data migration.

## Test strategy

- **Backend** (`make backend-test`):
  - mint, state and commands, with the per-family authorization matrix (another family's device gets 404);
  - cast-token scope (it can't read other sessions);
  - expiry and revocation;
  - command idempotency;
  - 60-s stale-session end;
  - APNs payload shape, against fixtures generated from the shared attributes type;
  - rate limits.
- **Receiver:** unit tests for state mapping and command execution, with a fake `PlayerManager`; contract tests against the relay's schemas; rejection of URLs outside the CDN.
- **App** (`make kit-test`):
  - B's wake branches (as in revisions 1-2, plus a held Play dropped at T2, and "SDK says connected, receiver gone");
  - the S wake (backend state first, then SDK);
  - commands routed through the relay when the SDK is disconnected;
  - the fallback to DMR.
- **Extension:** commands map to relay calls; attributes decode across schema versions.
- **Device:** the phase 6 list, and each Phase 0 run.

## Instrumentation plan (Phase 0)

### 0a. No build, current TestFlight build (tests W)

1. **Setup.** Plug the phone in. Launch the app from the Home Screen, **not from Xcode** (a debugger stops suspension). Start the capture:

   ```sh
   idevicesyslog --no-colors -o ~/Desktop/cast-0a.log
   ```

   For `.info` lines, also stream in Console.app with Action > Include Info Messages, process `MagicWoodsPlayer`.
2. **Run.** Note the time of each step.
   - **T0:** cast a story with at least three stories after it. **T0+1 min:** lock.
   - **T+5 min, lock screen** (do not unlock): is the Magic Woods player shown? Tap Pause, wait 10 s, tap Play, then tap Next. For each, does the speaker follow, and after how many seconds?
   - **T+20 min:** repeat.
   - **T+21:** unlock, open the app, watch it for 60 s (note what shows at about 0, 5, 15 and 60 s), then tap Play once and note where it plays. Stop the capture.
3. **Filter** (the bundle id is `APP_BUNDLE_ID` in the `Makefile`):

   ```sh
   grep -E 'MagicWoodsPlayer' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-app.log
   grep -i -E 'runningboardd.*magicwoodsplayer|mediaremoted.*magicwoodsplayer|magicwoodsplayer.*(suspend|resum|socket|jetsam|memorystatus|terminat)' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-os.log
   ```

4. **Read:**
   - Suspension: how long after the lock.
   - Whether each lock-screen tap resumes our process.
   - `mediaremoted` lines that name us (still the Now Playing client?).
   - Jetsam.
   - Our `cast` lines: "session suspended, reason N" (1 = app backgrounded, 2 = network error, 3 = not reachable, 4 = app terminated), "session ended with an error…", "session ended: … lost …", "joining / not joining…".
   - The process id before and after.

### Spotify empirical check

The procedure is in Q2. It runs on the same day, before or after 0a, with the same speaker.

### 0b. Diagnostics build (`feat/cast-diag`)

`MagicWoods`/`cast-diag`, at `.notice`, with `privacy: .public` and no names, URLs or ids:

- `launch`;
- `bg enter` / `fg enter` (SDK `connectionState`, `hasConnectedCastSession`, `rmc.connected`, the cached player state and its age, discovery, audio-session flags, `backgroundTimeRemaining`, seconds away);
- `bg tick` every 10 s;
- `fg snapshot` at +1, +3, +10, +30 and +60 s;
- every SDK listener callback, with reason or error code;
- `status` (nonce match, item index);
- `model <old> -> <new>`;
- `remote command <kind> received` (app state, SDK state, `rmc.connected`), then `→ <sent|held|dropped|failed> after <ms>` and `acknowledged after <ms>`;
- `now-playing published`;
- `audio session` changes (`MWPKit`/`audio-session` at `.notice`);
- the redacted SDK logs as `MagicWoods`/`gck`, behind the approved hidden switch (off by default, internal testers only);
- a hidden setting for `suspendSessionsWhenBackgrounded` `YES`/`NO`.

**The keep-alive setting from revision 2 is withdrawn:** please drop it from `feat/cast-diag`.

**Runs.** For each of `NO` and `YES`, repeat the 0a procedure with the lock-screen block. Capture with:

```sh
idevicesyslog --no-colors -p MagicWoodsPlayer -m cast- -o ~/Desktop/cast-0b-<NO|YES>.log
```

Also do an unfiltered capture for the system lines.

### How to read the results

| Observation | Means | Next |
|---|---|---|
| No lock-screen player at 5 or 20 min, or taps don't move the speaker within 3 s | W fails (expected) | S's spike, with B now |
| The player is shown, taps resume our process, and the speaker follows within 3 s at 20 min | W works on iOS 27 | Reconsider: B + W may be enough for requirement 3, but the lock-screen *state* still goes stale; S stays preferable for consistency |
| `bg tick` stops within about 30 s of `bg enter` | Q1 confirmed | — |
| `NO`: `connectionState` = 2, the status about 1,200 s old at `fg enter`, then nothing | Stale "connected" | B's T1 probe and suspend |
| `YES`: no `didSuspend reason 1` at background | The 4.6.1 rule | B uses an explicit suspend |
| A process id change, or a jetsam line | Cold launch | The snapshot and relaunch path are mandatory |
| Spotify: an extension process is launched by a tap; the main app suspended | Spotify uses remote sessions | Strong support for S |
| Spotify: never suspended; the video pauses the speaker | Spotify keeps audio engaged | S is still the compliant route; Spotify's behaviour is not a pattern to copy |

## Known / Inferred / Unknown

**Known (verified this session):**

- The app is suspended-capable while casting: no engaged audio.
- `NO` contradicts the header.
- An Apple engineer: MediaPlayer's lock-screen info needs engaged audio (2024).
- The Cast SDK has no iOS lock-screen support.
- Pocket Casts has no reliable lock-screen controls while casting.
- iOS 27 remote media sessions exist on our deployment target: an extension handles commands; APNs `nowplaying` pushes update the session while the app isn't running; `requestToBecomeSystemPrimary` only from the foreground.
- Spotify's docs: the phone is a remote, and the state is shared across Connect devices.
- Spotify's Cast app id and namespace (from open-source code; unofficial).
- Custom receivers: a $5 registration, test devices by serial number, publishing for all devices, HTTPS.
- Custom namespaces are limited to 64 KB per message.
- Our backend: one serialized sync Lambda; the device-token model.
- Internal TestFlight has no beta review.

**Inferred:**

- Spotify's speaker side is a Connect device talking to Spotify's cloud.
- Spotify's iOS app engaged audio to get lock-screen controls before iOS 27.
- A lock-screen tap launches the remote-session extension even with the app suspended.
- CarPlay's Now Playing follows the lock screen's client.
- The app's CarPlay scene keeps the app running while it is on the car's screen.

**Unknown (each one answered by Phase 0, the spike or Phase 3):**

- What Spotify does on iOS 27 (the empirical check).
- Whether remote sessions show and stay at 20 minutes, and whether commands launch the extension while the app is suspended, with what latency (spike A).
- Whether the Cast SDK works in the extension (B).
- APNs `nowplaying` update latency and throttling (C).
- CarPlay support for remote sessions (D).
- Coexistence with MediaPlayer for local playback (E).
- CAF's paused-idle behaviour, and the option to extend it (Phase 3).
- Whether `YES` suspends an audio-mode app (4.6.1).
- Which SDK callback follows a wake under `NO`.
- Jetsam during the field lock.

## Task breakdown

1. **Owner:** 0a with the lock-screen block, plus the Spotify check. Post the filtered logs and timings on #149.
2. **Done (#155):** 0b, without the keep-alive setting.
3. **Owner:** 0b runs with `NO` and `YES`. Decision note on #149.
4. **Phase 1 (B on DMR): shipped in #159,** as described in "Phase 1 as built". Left: the 20-minute lock test on a device. The original plan:
   - `CastSessionModel` wake model, the snapshot and projection, the Lost-connection notice, background command handling;
   - deleting the sightings, status-text and rescan code in `CastController.swift` / `CastSightings.swift`;
   - views;
   - tests: `CastWakeModelTests`, projection tables, `make kit-test` twice, `make kit-lint`, `make app-build`, the UI smoke test;
   - `docs/testing/cast.md` 8b/8c rewritten.
5. **Phase 2 spike (A-E).** It needs an APNs sandbox key, created by the owner in the Apple Developer account (Keys → Apple Push Notifications service), kept outside the repo. Go/no-go note on #149.
6. **Phase 3 receiver.**
   - The new `receiver/` directory: static CAF app, tests, `make receiver-test`, `make receiver-deploy` (to CloudFront).
   - Cast console registration and test devices (owner); publish.
   - The app-id switch in `CastController.setUpContext`; `project.yml` `NSBonjourServices`.
7. **Phase 4 relay.**
   - `docs/cast-relay-contract.md` first.
   - `infra/modules/cast-relay` (Lambda, WebSocket API, routes, IAM, an SSM parameter for the APNs key, alarms).
   - `backend/src/mwp/cast.py` (+ tests).
   - `make infra-plan` / `make infra-apply` (owner applies).
8. **Phase 5 app and extension.**
   - The extension target in `project.yml` and a shared keychain group.
   - Mint and bind, start and update the remote session, the relay command path, the backend wake, CarPlay via the relay if needed.
   - Tests.
9. **Phase 6 device verification**, then close #149.

## Owner decisions

1. **Unconfirmed Play:** "Lost connection to <speaker>" with Reconnect / Play on this phone. Never auto-play on the phone; held commands that time out are dropped. (2026-12-16; applied in B.)
2. **Lock-screen and CarPlay control while locked: required,** including while paused, until casting ends. (2026-12-16; S.)
3. **Hidden SDK-log switch:** approved, off by default, internal testers only. (2026-12-16; 0b.)
4. **Silent-audio keep-alive:** rejected, even for internal builds. (2026-12-16.)

## Open questions (need a human decision)

1. **Cloud dependency.** Lock-screen control will need the phone and the speaker online, and our backend up. Acceptable? Recommended: yes. Spotify works the same way, and the speaker already needs the internet for our CDN.
2. **Accounts.** The owner creates (a) an APNs auth key, sandbox for the spike and then production, stored outside the repo and later in SSM; and (b) a Google Cast developer registration ($5), with the family speakers' serial numbers added as test devices. OK to proceed?
3. **Paused lifetime.** How long may a paused cast stay controllable before the receiver closes itself? Proposed: until Stop casting, at most 2 h paused.
4. **Other family phones.** Should every phone in the family see and control the session on its lock screen (push-to-start to the family's devices), or only the phone that started it? Recommended: only the starting phone first; the others later.

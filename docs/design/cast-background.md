# Cast across a long lock (#149, #101): design

Status: draft, revision 2 (the owner's answers folded in: control from the lock screen and CarPlay while locked is now required) · 2026-12-16 · Refs #149 (follows #101 and PR #150)

Sources checked on 2026-12-16:

- **Google Cast iOS sender SDK 4.8.6.** This is the version pinned in `App/Package.resolved`, and the latest per the release notes (2026-07-27).
  - Headers read in the resolved package:
    - `GCKCastOptions.h`: `suspendSessionsWhenBackgrounded`, `physicalVolumeButtonsWillControlDeviceVolume`, `disableDiscoveryAutostart`, `startDiscoveryAfterFirstTapOnCastButton`, `sharedContainerIdentifier`.
    - `GCKSessionManager.h`: automatic resumption, `endSessionAndStopCasting:`, `suspendSessionWithReason:`.
    - `GCKCommon.h`: `GCKConnectionState`, `GCKConnectionSuspendReason`.
    - `GCKRemoteMediaClient.h`.
    - `GCKUICastContainerViewController.h`.
    - `GCKLogger.h` / `GCKLoggerFilter.h`.
  - The binary itself, checked with `strings` and `otool`:
    - no `MPRemoteCommandCenter`, `MPNowPlayingInfoCenter` or `AVAudioSession` references;
    - it does use `AVCustomRoutingController` and `beginBackgroundTask…`;
    - its Mach-O header carries the `APP_EXTENSION_SAFE` flag.
- **Google Cast docs:**
  - "Integrate Cast into your iOS app" ("How session management works");
  - the `GCKCastOptions` reference;
  - the sender design checklist ("Resumes cast", Required; "Lock screen", marked "Required (Android only)"; "it is not possible to implement notifications in iOS");
  - the Web Receiver `CastReceiverOptions` reference (`maxInactivity`, `disableIdleTimeout`);
  - the release notes (iOS sender 4.6.1, 4.7.0, 4.8.x).
- **Google's sample `googlecast/CastVideos-ios`** (last push 2024-04-29): `AppDelegate.swift`, `Info.plist`.
- **Pocket Casts iOS** (`Automattic/pocket-casts-ios`, open source, in the App Store):
  - `podcasts/Google Cast/GoogleCastManager.swift` and `podcasts/PlaybackManager.swift` (Cast options; no audio session while casting);
  - issue #57 ("Chromecast: controls not working properly": no lock-screen controls while casting, with Spotify cited as working).
- **Apple:**
  - "Configuring background execution modes";
  - "Configuring your app for media playback";
  - "Handling external player events notifications" (MediaPlayer);
  - the `MPRemoteCommandCenter` reference;
  - the **Now Playing framework** (iOS 27.0+): the overview, `RemoteMediaSession`, `RemoteMediaSessionExtension`, `requestToBecomeSystemPrimary()` and the article "Publishing remote media sessions";
  - WWDC26 session 312 "Meet the Now Playing framework" (via its published notes);
  - AVRouting (`AVCustomRoutingController`);
  - the retired "App Programming Guide for iOS: Background Execution" (2017-03-27, via the Internet Archive);
  - App Store Review Guidelines 2.5.4;
  - Apple Developer Forums threads 760485 (an Apple engineer's answer, Aug 2024) and 108520.
- **Indirect evidence:**
  - open-source YouTube "Lounge" clients (`casttube`, `pyytlounge`, `ytcast`);
  - Spotify community reports (no official Spotify source exists).
- **This repo:** `origin/main` 059aa66 (PR #150 merged); `docs/testing/cast.md`; `docs/release.md` (internal TestFlight has no beta review).

## Problem and goals

On a real phone and a Google speaker, the owner casts a story, locks the phone, and opens the app about 15 minutes later. By then the story has ended on the speaker, and its queue may have moved on to the next one. The app shows Play, not the speaker's state, even after more than 60 s in the app. Tapping Play plays the story on the phone while the speaker is (or was) playing. The owner had to stop the speaker by voice and reconnect. PR #150 had been tested only against fakes, and did not fix this (#149, build 49).

**The owner's bar (success criteria).** It should behave like Spotify.

1. **Wake.** After 20 minutes or more locked or in the background, switching back shows at once that the app is still casting, and roughly where it is. The speaker's real state is confirmed soon after (target: p50 within 2 s, p95 within 5 s).
2. **Controls in the app** act on the speaker: Pause, Play, Next, Previous and seek.
3. **Lock screen and CarPlay while locked (required, owner, 2026-12-16).** Pause, Play, Next and Previous on the lock screen, in Control Center and in CarPlay act on the speaker, at any point in a long lock. Target: the speaker follows within 1 s; 3 s at most.
4. **Unconfirmed Play (owner's answer 1).** When the speaker's state can't be confirmed, Play shows "Lost connection to <speaker>" with **Reconnect** and **Play on this phone**. The app never plays on the phone by itself. A held command that times out is dropped.
5. **Never touch another sender's media.** Nothing that belongs to another sender is stopped, paused, replaced or loaded over. This is PR #150's rule, kept.

**Non-goals.** Multi-room groups. Moving off the Default Media Receiver within this change (option D is a later phase).

## Context: what exists today

- **Background mode.** `UIBackgroundModes` = `audio` (`App/Info.plist`).
- **Cast setup** (`App/Sources/Cast/CastController.swift:21-42`).
  - Default Media Receiver.
  - `GCKLogger` off (`:24-25`): media URLs carry the audio key.
  - `options.suspendSessionsWhenBackgrounded = false` (`:30`). It has been there since the initial commit, with no reason given anywhere (`git log -S`).
  - `physicalVolumeButtonsWillControlDeviceVolume = false` (`:35`).
  - `launchOptions = GCKLaunchOptions(relaunchIfRunning: false)` (`:39`).
- **Local audio while casting.**
  - Once the story is on the speaker, the model calls `hooks.deactivateLocalAudio` (`Packages/MWPKit/Sources/MWPKit/Cast/CastSessionModel.swift:809, 942, 950, 1342`; wired at `App/Sources/AppContainer.swift:405`).
  - That calls `AudioSessionController.deactivateIfIdle` (`Packages/MWPKit/Sources/MWPKit/System/AudioSessionController.swift:189-209`), which hands the playback session back to other apps.
  - `activate()` does nothing while the player is remote (`:107-110`).
  - All that is left is the silent `.ambient` volume watch (`:135-167`). It runs only while `isAvailable && isForeground` (`Packages/MWPKit/Sources/MWPKit/Cast/CastVolumeModel.swift:122`; `isForeground` comes from `scenePhase` in `App/Sources/Views/RootView.swift:67-69`), and is released when that becomes false (`AppContainer.swift:424-440`).
  - Interruptions and route changes while casting only save the place; they never pause the speaker (`AudioSessionController.swift:310-357`).
- **Lock screen.**
  - `NowPlayingController` (`Packages/MWPKit/Sources/MWPKit/System/NowPlayingController.swift`) publishes `MPNowPlayingInfoCenter` info and registers `MPRemoteCommandCenter` handlers that drive the engine. While casting, the engine sends them on to the speaker.
  - Nothing logs a remote command.
- **Receiver queue.** Up to 50 stories that play on by themselves, "with the app suspended (phone locked)" (`Packages/MWPKit/Sources/MWPKit/Cast/RemoteQueue.swift:4-6`).
- **Wake path** (`CastSessionModel.swift:643-662`):
  - `.connected`: `castPlayer.resync()`, which applies the SDK's cached status (`Packages/MWPKit/Sources/MWPKit/Playback/CastAudioPlayer.swift:381-392`).
  - `.suspended`: waits for the SDK.
  - `.idle`: `rejoinOnWake()` / `runWakeRejoin` (`:693-772`), with the sighting and status-text gate `wakeVerdict` (`:674-683`).
- **Logging.**
  - `MagicWoods`/`cast` (controller and bridge) and `MWPKit`/`cast` (model).
  - `didFailToStartCastSession` drops its error (`CastController.swift:188-193`).
  - Nothing logs lifecycle timing, the SDK's connection state, how old the cached status is, or remote commands.
  - No device log of the failure exists.
  - An engineer is building the Phase 0b diagnostics on `feat/cast-diag`.
- **Distribution.** Internal TestFlight only: "There is no beta review for internal testing" (`docs/release.md:179-180`).

## Q1. What happens when the phone locks while casting

Each step is marked: verified (code or docs), likely, inferred, or unknown.

1. **Casting.** The playback session is inactive. While the app is in front, only the silent `.ambient` session is active. *(Verified: code.)*
2. **Lock.** The scene goes to the background and `.ambient` is released. The app now has no active audio session and plays nothing. *(Verified: code.)*
3. **iOS suspends the app.** *(The rule is verified in Apple's docs. That it happens to this app, and how fast, is likely; Phase 0 step 1 confirms it.)*
   - Apple: background audio keeps an app running "as long as it is playing audio or video content… However, if recording or playback stops, the system suspends the app" (retired guide).
   - "Typically, an app is in a suspended state when it's in the background" ("Configuring background execution modes").
4. **The SDK is not told.** Under `NO`, the SDK keeps the session "connected". The header reserves `NO` for apps "able to maintain network connections indefinitely while in the background" (`GCKCastOptions.h:92-100`). *(Verified.)*
5. **The receiver drops the phone.** The receiver closes a silent sender after `maxInactivity`: "Default value is 10 seconds". After an implicit disconnect the receiver "should keep playing" (design checklist), and the 50-story queue plays on. *(The documented behaviour is verified; that the Default Media Receiver uses the default value is inferred.)* iOS "may tear down socket connections while your app is suspended" (retired guide).
6. **Wake.** The SDK holds a dead socket. What it reports, and when, is **unknown**. The app then goes either into a stale `.connected` state that applies a status 15 minutes old, or into `.idle`. There, the sighting and status-text gate (never run on a device) offers Reconnect, or says "stopped", and Play goes to the phone. That matches the field report.
7. **Or a cold launch.** Jetsam may have ended the process during the lock. *(Possible; logged in Phase 0.)*
8. **Lock-screen commands during the lock** reach a suspended app. Whether iOS still lists it as Now Playing, wakes it, and whether its dead Cast socket can carry the command: see Q3.

**On the hypothesis.** Half of it holds. Handing back the audio session does let iOS suspend the app. The defects are two:

- a Cast setting whose documented precondition the app doesn't meet;
- a home-grown wake inference that has been tested only against fakes.

Under the owner's new requirement 3, though, *what keeps the app alive while casting* becomes the central question (Q3).

**Caveat.** The 4.6.1 release note ("Fixed a problem where backgrounded Cast sessions are suspended for applications that allow background execution") suggests the SDK may skip the background suspension for apps that declare a background mode, even with `YES`. Phase 0b tests this.

## Q2. How others keep or restore cast state

- **Google's sample (CastVideos-ios).** Default options (suspend: `YES`), no `UIBackgroundModes`. It is suspended in the background; the SDK suspends the session and resumes it in the foreground. Google's documented model: "The framework automatically suspends sessions when the sender app is going into the background and attempts to resume them when the app returns to the foreground" (integration guide; `GCKSessionManager.h:26-31`). Required: the sender "should restore its connected state after an implicit disconnect" ("Resumes cast").
- **Pocket Casts.** Same architecture as ours: default `YES`, and no audio session while casting (`activateAudioSession` returns early when "connectedOrConnectingToDevice"). Its open issue #57 records the cost: "When I am casting something to a Chromecast device, there are currently no playback controls shown on the lock screen… We initially told the user this is not possible due to the Chromecast SDK, however, I noticed Spotify works correctly when casting". *(Verified.)*
- **YouTube** *(inferred)*. Cloud "Lounge" session: the phone talks to the TV through YouTube's servers.
- **Spotify** *(inferred, community evidence only)*. Spotify Connect: the speaker streams from Spotify's servers, and the state lives in Spotify's cloud. A community report says a Connect session started from an iPhone stops and disconnects from a Google Home "if another app on the iPhone begins using audio", but not when started from an iPad. That fits Spotify holding an active, interruptible audio session on the phone while it controls a speaker, which keeps it running and keeps it Now Playing. Phase 0 step 7 checks this on the owner's phone (does Spotify's process stay running while casting?).

## Q3. Lock screen and CarPlay while locked

**What decides it:**

- **Commands go to the Now Playing app.** "These controls send remote control events to the app that's currently or was most recently playing… An app doesn't receive remote control events until it begins playing content" ("Handling external player events notifications"). *(Verified.)*
- **The Now Playing info needs active audio hardware.** An Apple engineer, answering "I need to play a sound on my iPhone for the control to be displayed… playing a silent sound would be the only solution?": "The audio hardware needs to be engaged for the `MPNowPlayingInfoCenter` to be populated", followed by a quote of 2.5.4 (Developer Forums 760485, Aug 2024). *(Verified. It is a forum answer, not documentation.)*
  - Once the app hands its session back while casting (as now), the lock-screen controls are expected to vanish, or to show only sometimes. That is exactly Pocket Casts #57. *(Likely; Phase 0 tests it at 5 and 20 minutes.)*
  - Whether ownership survives with a **non-mixable `.playback` session that is active but plays nothing** is unknown. The forum answer suggests that "engaged" means playing.
- **Does a command wake a suspended Now Playing app?**
  - For a paused local-audio app, iOS delivers the command and the app may start audio from it. This is common practice for podcast apps; Apple documents no time budget.
  - For us, even when woken, the Cast socket is dead (Q1). The command would need an SDK resume or join *in the background*. The SDK documents resumption only "when the application resumes or restarts", and the binary takes `beginBackgroundTask`. Feasibility and latency are unknown.
  - *(Inferred; tested in Phase 0b.)*
- **The Google Cast SDK provides nothing for the lock screen on iOS.**
  - The checklist marks lock-screen controls "Required (Android only)" and says "it is not possible to implement notifications in iOS".
  - The 4.8.6 binary references no `MPRemoteCommandCenter`, `MPNowPlayingInfoCenter` or `AVAudioSession`.
  - `GCKUICastContainerViewController` is an in-app mini-controller container.
  - `physicalVolumeButtonsWillControlDeviceVolume` maps the phone's volume buttons to the speaker "when a Cast session is active", and only while the SDK runs.
  - The SDK's `AVCustomRoutingController` use is for the system route picker (AVRouting "Display[s] custom destinations… in the system route picker"). It does not keep an app running.
  - *(Verified.)*
- **Apple's sanctioned pattern exists, and is new: the Now Playing framework's remote media sessions (iOS 27.0+, our deployment target is 27.0).**
  - "A remote session represents media playback happening on an external device such as a speaker, streaming stick, or smart TV… the framework makes the external device's playback available for display on the Lock Screen and Control Center. Your app extension handles any commands the system routes back to the device."
  - The extension point is `com.apple.nowplaying.remote-media`. The app starts and updates sessions with `RemoteMediaSession`, and calls `requestToBecomeSystemPrimary()`, which works only "in the foreground".
  - While the app isn't running, a server keeps the state current through APNs pushes of type `nowplaying`.
  - Apple's intended flow (WWDC26 312): "speaker → server → APNs push → the system launches your app extension". Commands go back extension → server → device.
  - For the Default Media Receiver there is no server path. The extension would have to reach the speaker itself: the Cast SDK binary is flagged `APP_EXTENSION_SAFE`, but whether discovery, local network access and joining a session work from an extension is unknown, and Google doesn't document it. Alternatively, a custom receiver with a cloud channel (options D and E).
  - CarPlay support for *remote* sessions is not stated (the framework lists CarPlay for its Now Playing interface; the remote-session article lists the Lock Screen and Control Center).
  - The framework is three months old, with open forum reports (push-to-start sessions not appearing).
  - *(Verified from docs; feasibility unknown.)*
- **Keeping an audio session "for remote playback".** AirPlay apps stay alive because AVFoundation really plays to the AirPlay route. Apple sanctions no "keep a session active while another protocol plays" pattern. The forum answer above points at 2.5.4, and the retired guide says "Apps that play audio content in the background must play audible content and not silence". *(Verified.)*
- **CarPlay.** CarPlay's Now Playing reads the same Now Playing client as the lock screen, so it works exactly when the lock screen does (inferred). Controlling a home Cast speaker from CarPlay needs the car within the speaker's Wi-Fi, which is a rare case. It is covered by whichever lock-screen option ships, and tested once (8b.3).

**App Store risk, rated:**

| Approach | Rating | Basis |
|---|---|---|
| Handing back the session (today), SDK suspend and resume | None | Google's default; nothing in the background |
| Wake on command, no keep-alive (W) | None | Standard Now Playing use |
| Keep-alive: active `.playback` session plus silent audio while casting (K) | **High** if submitted to App Review (App Store or external TestFlight). None for internal TestFlight (no beta review) | 2.5.4; "must play audible content and not silence"; Apple engineer's answer (forum 760485). Spotify appears to do this (inferred), which is no precedent for a small app |
| Remote media session (R) | Low | Apple's own API built for this case. The risk is maturity, not review |

## Options considered

| | **W.** Wake on command (today's session handling + B) | **K.** Remote-control keep-alive while casting | **R.** iOS 27 remote media session + extension | **B.** Resume-first wake model (all options need it as fallback) | **D/E.** Custom receiver (+ cloud state) |
|---|---|---|---|---|---|
| How | Keep MP info; on a command, take a background task, resume or join the Cast session, send | While our story is on the speaker: non-mixable `.playback` session active, looping silence; the Cast socket stays alive (`NO` is then legitimate); release when idle | Publish the speaker's playback as a remote session; an extension handles commands and reaches the speaker | SDK suspend and resume; on wake, provisional state, held commands, a clear Reconnect | Own receiver app id; optionally state in our backend, pushed by APNs |
| Lock screen / CarPlay while locked | Probably fails: controls expected to vanish once the hardware isn't engaged; dead socket | **Yes**, at once (the app is running, the session is live) | Lock screen and Control Center yes; CarPlay unknown; state stale after an auto-advance unless a server pushes | No | With R: yes, Spotify-like |
| Wake (requirement 1) | Via B | Instant (the session never broke) | Via B | p50 ≤ 2 s target | Instant (cloud) |
| App Store risk | None | **High** (internal TestFlight: none) | Low | None | Low |
| Battery | Best | Worst: audio I/O and Wi-Fi held all night (to be measured, Phase 0c) | Good | Best | Good |
| Side effects | — | Non-mixable: another app's audio interrupts us, and keep-alive stops until the interruption ends. Starting it interrupts other apps (once, when casting begins, as local playback does today) | New extension target, push entitlement; a backend for state updates | Nothing new | Hosting, Cast console, receiver code, backend |
| Cost | Small | Small to medium (2-3 days) | High (spike 2-3 days, then 1-2 weeks, more with a server) | Medium (2-4 days) | Highest |
| Fails safe | Commands that can't reach the speaker are dropped with a notice | Commands go only to the live session; the nonce gate stays; interruptions never pause the speaker (`AudioSessionController.swift:310-324`) | Extension acts only on the recorded session and device, with the nonce | Nonce gate; never an automatic `startSession`; held commands dropped | Our app id makes "ours" unambiguous |
| Reversible | Yes | Yes (one switch) | Yes | Yes | Hard |

Silent audio is also the only way found to keep the process and the socket alive. A background task lasts about 30 s, and VoIP or other modes would be misuse.

## Decision

**Recommendation:**

- **K now, for internal builds, on top of B.** Add **K (remote-control keep-alive)**, behind a build setting that is on for internal TestFlight and off for any build submitted to App Review. Under it sits **B's wake model** as the fallback for whenever keep-alive isn't running: an interruption, jetsam, a long pause, a relaunch.
- **A spike of R in parallel.** R is the compliant path, and must replace K before any App Store or external TestFlight submission.
- **Confirm first.** Phase 0 runs before building. It must show that W fails (as the forum answer and Pocket Casts #57 predict) and that K meets requirement 3 within an acceptable battery cost.

**Why.**

- K is the only option that verifiably meets requirement 3, including CarPlay, with the SDK and the receiver we have. It also fixes the wake instantly, because the session never breaks.
- Its high App Store risk does not apply to today's distribution (internal TestFlight, no beta review). It does apply to any wider release, hence the switch and R.
- R is Apple's designed answer. But the command path from an extension to a Default Media Receiver is unproven. And without a server, the lock screen goes stale when the speaker moves on to the next story. Building it before a spike would be a bet.

**What we give up.**

- Battery while casting with the phone locked (measured in Phase 0c, with a budget).
- Mixing with other apps' audio while casting: keep-alive is non-mixable, because a mixable session can't own Now Playing.
- Guaranteed App Store eligibility, until R lands.

**What would change it:**

- **W works in Phase 0** (commands at 5 and 20 minutes reach the speaker within 3 s): drop K, ship B + W.
- **K's battery cost is over budget:** limit keep-alive to playing (not paused), or go straight to R.
- **The owner plans App Store or external distribution soon:** R first, and K only as a stopgap on internal builds.
- **The R spike proves the extension can join the session and send a command within 1 s, with state staying acceptable:** R replaces K sooner.

## Design

### K. Remote-control keep-alive (MWPKit `AudioSessionController`, app wiring)

- **A new mode, `remoteKeepAlive`.** It shares the existing serial session-op queue (`runSessionOp`).
  - Category `.playback`, mode `.default` (`.spokenAudio` is fine), **no `mixWithOthers`**: a mixable session can't be Now Playing.
  - A silent `AVAudioPlayer` loop, with a small bundled silent file, volume 0 and `numberOfLoops = -1`.
  - It replaces the `.ambient` volume watch while it runs: an active playback session also reports the phone's volume, so the volume popup keeps working in the foreground.
- **When it starts.** When the story is on our speaker (`engine.activePlayerKind == .remote`) and the session is connected with our nonce. It replaces `hooks.deactivateLocalAudio` at the handover.
- **When it stops** (with `notifyOthersOnDeactivation`, as `deactivateIfIdle` does today):
  - the session ends;
  - the speaker's queue ends;
  - the sleep timer stops the speaker (Spotify handback #124 still gives the audio back);
  - the speaker is paused for more than `keepAlivePausedLimit` (default 10 min, tunable after Phase 0c);
  - the media is not ours (detached).
- **Interruptions** (a call, another app). The existing handler already never pauses the speaker while casting. Keep-alive marks itself stopped. On `.ended` with `shouldResume` it restarts. Without it, keep-alive stays off; if the app is in the background, the session is suspended (next point) and B takes over at the wake.
- **When keep-alive stops while the app is in the background** (and CarPlay is not connected), call `sessionManager.suspendSession(with: .appBackgrounded)`, so the SDK's resume path, not a dead socket, is what the wake finds. `suspendSessionsWhenBackgrounded` stays `NO`: while keep-alive runs, the header's precondition is met.
- **Now Playing.** `NowPlayingController` keeps publishing the speaker's story and place. With the hardware engaged, the lock screen and CarPlay show it, and `MPRemoteCommandCenter` handlers run in the live app and go straight to `GCKRemoteMediaClient`.
- **Build switch.** `MWP_CAST_KEEP_ALIVE` (an xcconfig value read through Info.plist): `YES` for internal TestFlight, `NO` for any App Review build. `make app-testflight-check` prints which it is. With `NO`, the app behaves as W + B.

### B. Resume-first wake model (fallback; replaces PR #150's gate)

Unchanged from revision 1, with the owner's answer 1 applied:

1. **At once: provisional state.** Show "Casting to <device>", syncing, with the last known story and place. A playing status is projected forward through the stored queue durations. Taps are held.
2. **SDK connected:** `requestStatus`, deadline **T1 = 3 s**. If silent, `suspendSessionWithReason:.networkError` makes the SDK reconnect.
3. **SDK resuming:** wait for `didResume` and the first status, up to **T2 = 12 s** from the wake.
4. **First status:**
   - ours (nonce): follow, and run the held command if it still applies;
   - not ours: detach without ending (PR #150's rule);
   - nothing loaded, or ended: "<device> stopped."
5. **Ended, failed, or T2 elapsed:** "Lost connection to <speaker>." with **Reconnect** and **Play on this phone**. Held commands are **dropped**, and the notice says so. Never auto-play on the phone.
6. **Reconnect** is consent: `startSession(deviceID)` (joins, because `relaunchIfRunning` is NO), then the nonce rule. A busy speaker with media that isn't ours keeps the existing confirmation.

Further parts of B:

- **Lock-screen and CarPlay commands when keep-alive isn't running** (the W path): take a background task, and follow steps 2 to 5 with a 3 s hold. If the speaker can't be reached, drop the command and post the notice for the next wake. Never play on the phone.
- **Persisted snapshot** (for cold launches): the last status, the time, and the queue's episode ids and durations, next to the resume marker and the nonce. No URLs, no key.
- **Deleted:** the sighting and status-text verdict and recording, `rescanSpeakers` / `rescanFinished`, the automatic join, and "Play plays on the phone when unsure".
- **Kept:** the nonce gate, the not-ours detach, Stop and Disconnect, and relaunch adoption.

### R. Spike: an iOS 27 remote media session (time-boxed, 2-3 days, a throwaway branch)

The spike answers these questions, in order:

1. Can an extension (`com.apple.nowplaying.remote-media`) link GoogleCast, get Local Network access, and join the app's running session? The session and device ids would be shared through an app group.
2. How long from a lock-screen tap to the speaker following, and does the system keep the extension alive between commands?
3. Does the session show in CarPlay?
4. Without a server, what does the lock screen show after an auto-advance? Is the app's own `update(_:)` before a lock (with queue and durations) good enough, or do we need APNs pushes (a custom receiver reporting to our backend, D/E)?
5. Does it coexist with `MPNowPlayingInfoCenter` for local playback? The framework warns against mixing it with MediaPlayer *for local playback*.

The output is a go/no-go note on #149.

### Interfaces

- `CastSessionModel.Hooks`:
  - loses `speakerSighting`, `rescanSpeakers` and `rescanFinished`;
  - gains `connectionState`, `suspendForReconnect`, `suspendForBackground`, `saveSnapshot` / `lastSnapshot`, and `keepAlive(on:)` (replacing `deactivateLocalAudio`).
- `AudioSessionController` gains `startRemoteKeepAlive()` / `stopRemoteKeepAlive()` and an `isKeepingAlive` flag.
- The views gain "Syncing with <device>…", the held-command spinner, and the Lost-connection notice.

## Security

- **Trust boundaries.**
  - The local network: any device can claim to be a receiver, and any sender can control the speaker.
  - Receiver status is untrusted: only the nonce, player state and item index are read.
  - Under R: the extension process, and app-group data (session id and device id only; no URLs, no key).
- **The owner's safety rule.**
  - Nothing automatic starts a session: only the SDK's resume of our session, or Reconnect.
  - Media without our nonce is never followed, paused or ended.
  - Keep-alive never sends anything to the speaker.
  - Lock-screen commands go only to the live session, or are dropped.
- **Secrets.**
  - `GCKLogger` stays off in shipped builds.
  - The diagnostics switch (approved by the owner: off by default, internal testers only) redacts every `http(s)://…` substring.
  - New log lines carry only booleans, enums, counts and durations, with `privacy: .public`.
- **Compliance.**
  - K's App Store risk is high (table in Q3). It is confined by the build switch to internal TestFlight, where there is no beta review.
  - The release checklist must refuse an App Review build with keep-alive on.

## Performance and operations

- **Budgets.**
  - Wake: provisional state on the first frame; confirmed p50 ≤ 2 s, p95 ≤ 5 s; give up at 12 s.
  - Lock-screen command to the speaker following: ≤ 1 s (K); ≤ 3 s (W/R) to count as passing.
  - **Battery (K):** the extra drain while locked and casting should be at most 2 percentage points per hour over the same run without keep-alive. This is a proposal; Phase 0c sets the real figure.
- **Observability.** The 0b lines stay in the product, including `remote command <kind> → <outcome> in <ms>` and `keep-alive on/off <reason>`.
- **Rollout.**
  - Internal TestFlight with keep-alive on.
  - `docs/testing/cast.md` 8b/8c rewritten, plus a lock-screen block (5 and 20 minutes) and CarPlay once.
  - Close #149 after three passing 20-minute runs.
- **Rollback.** Turn keep-alive off (falls back to W + B), or revert the model branch. No data is involved.

## Test strategy

- **Unit tests** (`make kit-test`):
  - **`AudioSessionController` keep-alive** with the fake session: start at the handover; stop for each of session end, queue end, sleep stop, paused over the limit, and detach; restart after an interruption with `shouldResume`; no restart without it; never pauses the speaker; volume watch not started while keep-alive runs.
  - **B wake branches**, as in revision 1, plus:
    - a held Play dropped at T2, and the engine never starting locally;
    - a background command with no keep-alive and the speaker unreachable: dropped, notice queued;
    - the fake's "SDK says connected, receiver gone" case.
  - **Projection table tests.**
- **Device:**
  - Phase 0 (below);
  - then `docs/testing/cast.md` 8b/8c rewritten, plus:
    - lock-screen Pause, Play, Next and Previous at 5 and 20 minutes;
    - CarPlay Next once (car within Wi-Fi);
    - a phone call and another app's audio during a cast lock (the speaker keeps playing; after the interruption, keep-alive and lock-screen control come back);
    - the battery run.

## Instrumentation plan (Phase 0)

### 0a. No build: today, current TestFlight build

This tests W as the app stands.

1. Plug the phone into the Mac. **Launch the app from the Home Screen, not from Xcode**: an attached debugger stops the app being suspended.
2. Start the capture:

   ```sh
   idevicesyslog --no-colors -o ~/Desktop/cast-0a.log
   ```

   Info-level lines may not be relayed. For those, also stream in Console.app: select the iPhone, then Action > Include Info Messages, filter on process `MagicWoodsPlayer`, and save at the end.
3. Record the battery level:

   ```sh
   ideviceinfo -q com.apple.mobile.battery -k BatteryCurrentCapacity
   ```

4. Note the wall-clock time at every step:
   - **T0**: cast a story with at least three stories after it. **T0+1 min**: lock.
   - **T+5 min, lock screen (do not unlock).** Wake the screen.
     - Is the Magic Woods player shown? Note the title and Play/Pause state.
     - Tap **Pause**: does the speaker pause, and after how many seconds?
     - Wait 10 s, then tap **Play**, then tap **Next**: does the speaker follow, and how long does each take?
     - Let the screen sleep.
   - **T+20 min, lock screen.** Repeat: player shown? Pause, Play, Next, with timings.
   - **T+21 min.** Unlock and open the app. Do nothing for 60 s, and note what it shows at about 0, 5, 15 and 60 s. Then tap Play once, and note where it plays.
   - Read the battery level again, then stop the capture.
5. Filter (the bundle id is `APP_BUNDLE_ID` in the `Makefile`):

   ```sh
   grep -E 'MagicWoodsPlayer' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-app.log
   grep -i -E 'runningboardd.*magicwoodsplayer|magicwoodsplayer.*(suspend|resum|socket|jetsam|memorystatus|terminat)|mediaremoted.*magicwoodsplayer' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-os.log
   ```

6. **What to read:**
   - `runningboardd`: our process suspended after the lock (and how soon); resumed at each lock-screen tap (does iOS wake it for the command?); any "Shutdown sockets" line.
   - `mediaremoted` lines that name our process (is it still the Now Playing client?).
   - Jetsam.
   - The existing `cast` lines: "session suspended, reason N" (1 = app backgrounded, 2 = network error, 3 = not reachable, 4 = app terminated); "session ended with an error: domain … code N"; "session ended: … lost …"; "joining / not joining / discovery has not seen…".
   - The process id before and after.
7. **Optional, about 25 min: Spotify.** Cast from Spotify, lock for 20 min, and check:
   - Does `runningboardd` keep Spotify's process running?
   - Do its lock-screen controls work at 5 and 20 min?
   - Does playing a video on the phone stop the speaker?

   If Spotify stays running and the video stops the speaker, Spotify uses a K-like keep-alive.

### 0b. Diagnostics build (`feat/cast-diag`, in progress)

The lines already specified in revision 1 (all `MagicWoods`/`cast-diag` at `.notice`, `privacy: .public`, no names, URLs or ids):

- `launch`;
- `bg enter` / `fg enter` (SDK `connectionState`, `hasConnectedCastSession`, `rmc.connected`, cached player state and its age, discovery, audio-session flags, `backgroundTimeRemaining`, seconds away);
- `bg tick` every 10 s;
- `fg snapshot` at +1, +3, +10, +30 and +60 s;
- every SDK listener callback, with reason or error code;
- every `status` (nonce match, item index);
- `model <old> -> <new>`;
- the redacted SDK logs as `MagicWoods`/`gck`, behind the approved hidden switch;
- a hidden switch for `suspendSessionsWhenBackgrounded` `YES`/`NO`.

**Added in revision 2 (please relay to the engineer):**

- **`remote command <kind> received`**, giving: app state (active/inactive/background), SDK `connectionState`, `rmc.connected`, and whether keep-alive is running. Then **`remote command <kind> → <sent|held|dropped|failed> after <ms>`**, and **`remote command <kind> acknowledged after <ms>`** when the next receiver status reflects it (pause → paused, next → item index + 1).
- **`now-playing published`**: playback rate and whether elapsed time is set, each time the info is published while casting (to correlate with the controls vanishing).
- **`audio session`**: category, `isOtherAudioPlaying`, and active/inactive at each change (`MWPKit`/`audio-session`, upgraded to `.notice`).
- **A third hidden setting, `keep-alive` (K) on/off, default off.** A minimal version for the device test only: a `.playback` session that is not mixable, plus a silent loop while the story is on the speaker, stopped when the session ends. It lets one build test W and K.

**Runs.** Use one speaker, a 20-minute lock and the 0a steps including the lock-screen block. Each run takes about 25 minutes. Capture with:

```sh
idevicesyslog --no-colors -p MagicWoodsPlayer -m cast- -o ~/Desktop/cast-0b-<run>.log
```

Also do an unfiltered capture for the `runningboardd` and `mediaremoted` lines.

1. `NO`, keep-alive off (today).
2. `YES`, keep-alive off (B + W).
3. `NO`, keep-alive on (K).

### 0c. Battery (K only)

Two 60-minute locked casts, the same story queue and Wi-Fi, keep-alive on and then off. Record `BatteryCurrentCapacity` at the start and end of each, with the phone *not* charging: unplug it, and plug it in only to read. The difference is K's cost per hour, measured against the budget.

### How to read the results

| Observation | Means | Next |
|---|---|---|
| Run 1 or 2: no Magic Woods player on the lock screen at 5 or 20 min, or taps do nothing, or the speaker follows only after more than 3 s | W fails (as predicted) | K (internal), with the R spike |
| Run 1 or 2: the player is shown; `remote command received` in background; acknowledged within 3 s at 20 min | W works | B + W; K not needed |
| Run 3: acknowledged within 1 s at 5 and 20 min; `bg tick` continues all the way through; no `session suspended` | K works | Build K + B |
| 0c: K costs more than the battery budget | Too costly | K only while playing (not paused), or R first |
| Run 3: a phone call or another app's audio stops keep-alive, and the controls vanish until reopening | Expected | Confirm B takes over at the wake; document it |
| `bg tick` stops within about 30 s of `bg enter` (runs 1 and 2) | Q1 confirmed | — |
| Run 1: `connectionState` = 2 with a status about 1,200 s old at `fg enter`, and nothing more for 10 s or longer | Stale "connected" | B's T1 probe and suspend |
| Run 2: no `didSuspend reason 1` at background | 4.6.1 rule: `YES` does nothing for audio-mode apps | B uses an explicit suspend |
| Process id changes, or a jetsam line | Cold launch | Snapshot and relaunch path are mandatory |

## Known / Inferred / Unknown

**Known (verified this session):**

- The app declares background `audio`, and hands back its playback session while casting.
- `suspendSessionsWhenBackgrounded = NO`; the header reserves it for apps that can hold connections in the background.
- Apple's background-audio rule, and 2.5.4.
- "Must play audible content and not silence."
- An Apple engineer: `MPNowPlayingInfoCenter` needs engaged audio hardware (forum, 2024).
- Remote commands go to the app "currently or… most recently playing".
- `maxInactivity` defaults to 10 s.
- Google's sample and Pocket Casts use `YES` with no session while casting, and Pocket Casts has no reliable lock-screen controls while casting (#57).
- The Cast SDK has no lock-screen or Now Playing integration on iOS (checklist, and the binary).
- The Now Playing framework's remote sessions exist on iOS 27.0, our deployment target. They use an extension, `requestToBecomeSystemPrimary()` only from the foreground, and APNs for updates while the app isn't running.
- The GoogleCast binary is flagged `APP_EXTENSION_SAFE`.
- Internal TestFlight has no beta review.

**Inferred:**

- iOS suspends this app within seconds of the lock.
- The receiver drops it after about 10 s and plays on.
- The field failure went through the `.idle` gate, or a stale "connected" branch.
- Spotify keeps a playback session active while controlling a speaker; YouTube uses a cloud session.
- Lock-screen controls disappear or become unreliable after the handback.
- CarPlay's Now Playing follows the lock screen's client.
- An attached debugger prevents suspension.

**Unknown (each one answered by Phase 0 or the R spike):**

- Whether iOS wakes the suspended app for a lock-screen command, and how much time it gets.
- Whether the SDK can resume or join in the background fast enough.
- Whether the lock-screen player is still shown at 5 and 20 minutes today.
- K's battery cost.
- Whether a non-mixable session that is active but silent keeps Now Playing (K plays silence, so this doesn't block K).
- Which SDK callback follows a wake under `NO`.
- Whether `YES` suspends an audio-mode app (4.6.1).
- Whether an app-requested suspension auto-resumes.
- Resume latency after 20+ minutes.
- Jetsam during the field lock.
- Whether `idevicesyslog` relays `.info`.
- R: Cast SDK and Local Network in an extension, command latency, CarPlay for remote sessions, staleness without a server, coexistence with MediaPlayer.
- Whether the app will ever go to App Review (decides how long K may live).

## Task breakdown

1. **Phase 0a device run** (owner, about 30 min, plus the optional 25-min Spotify check). Output: the logs, timings and battery levels, posted on #149.
2. **0b diagnostics** (`feat/cast-diag`, in progress), plus the revision-2 additions: remote-command lines, `now-playing published`, `audio session` at notice, and the minimal keep-alive hidden setting. Tests: the redactor unit test, `make kit-test`, `make app-build`.
3. **0b runs 1-3 and 0c battery** (owner). Decision note on #149, using the table.
4. **K in `AudioSessionController`** (`Packages/MWPKit/Sources/MWPKit/System/AudioSessionController.swift`, a silent resource in `App/Resources`, wiring in `App/Sources/AppContainer.swift`, the hook in `CastSessionModel`):
   - the stop rules, interruption restart and background suspend;
   - `MWP_CAST_KEEP_ALIVE` in the xcconfigs and Info.plist;
   - the `app-testflight-check` line;
   - tests as listed.
5. **B wake model** in `CastSessionModel` (provisional state, held commands, T1/T2, the Lost-connection notice), and background commands without keep-alive. Tests: `CastWakeModelTests`; `make kit-test` twice; `make kit-lint`.
6. **Snapshot and projection**, with table tests.
7. **Adapter clean-up** (`CastController.swift`, `CastSightings.swift`): delete the sighting, status-text and rescan code; add the hooks. `make app-build`, UI smoke test.
8. **Views**: syncing, held spinner, Lost connection with Reconnect / Play on this phone. UI tests.
9. **Docs**:
   - rewrite `docs/testing/cast.md` 8b/8c; add the lock-screen 5/20-minute block, CarPlay, interruptions and battery;
   - in `docs/release.md`: an App Review build must have keep-alive off.
10. **R spike** (parallel, time-boxed 2-3 days, throwaway branch). Go/no-go note on #149.
11. **TestFlight**, then the owner's three 20-minute runs with lock-screen checks. Close #149 only after these pass.

## Owner decisions (2026-12-16)

1. **Unconfirmed Play.** "Lost connection to <speaker>" with Reconnect / Play on this phone. Never auto-play on the phone; held commands that time out are dropped. *(Applied in B.)*
2. **Lock-screen and CarPlay control while locked: required.** *(Q3; K, plus R as the compliant path.)*
3. **Hidden SDK-log switch:** approved, off by default, internal testers only. *(0b.)*

## Open questions (need a human decision)

1. **Distribution.** Will Magic Woods be submitted to App Review (App Store, or external TestFlight with beta review), and when? If not within months, K on internal builds is acceptable, with R as planned. If soon, R must come first, and K stays a diagnostic. Recommended: K now (internal only), with the R spike started in parallel.
2. **Paused speaker.** How long may keep-alive run while the speaker is paused (default 10 min)? It trades battery against lock-screen Play working after a long pause. Recommended: 10 min, revisited after 0c.

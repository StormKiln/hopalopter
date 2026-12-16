# Cast across a long lock (#149, #101): design

Status: draft, for review · 2026-12-16 · Refs #149 (follows #101 and PR #150)

Sources checked on 2026-12-16:

- Google Cast iOS sender SDK **4.8.6** (the version pinned in `App/Package.resolved`; the latest per the release notes, released 2026-07-27). I read these headers in the resolved package: `GCKCastOptions.h` (`suspendSessionsWhenBackgrounded`, `disableDiscoveryAutostart`, `startDiscoveryAfterFirstTapOnCastButton`), `GCKSessionManager.h` (automatic resumption, `endSessionAndStopCasting:`, `suspendSessionWithReason:`), `GCKCommon.h` (`GCKConnectionState`, `GCKConnectionSuspendReason`), `GCKRemoteMediaClient.h` (`mediaStatus`, `approximateStreamPosition`) and `GCKLogger.h` / `GCKLoggerFilter.h` (logger delegate).
- Google Cast docs: "Integrate Cast into your iOS app" (section "How session management works"), the `GCKCastOptions` reference, the sender design checklist (section "Resumes cast", marked Required), the Web Receiver `CastReceiverOptions` reference (`maxInactivity`, `disableIdleTimeout`) and the release notes (iOS sender 4.6.1, 4.7.0, 4.8.x).
- Google's sample `googlecast/CastVideos-ios` (last push 2024-04-29): `CastVideos-swift/Classes/AppDelegate.swift` and `Supporting Files/Info.plist`.
- Apple: "Configuring background execution modes" (current), "Configuring your app for media playback" (current), and the retired "App Programming Guide for iOS: Background Execution" (2017-03-27, read through the Internet Archive because Apple now redirects it). App Store Review Guidelines, 2.5.4.
- Open-source YouTube "Lounge" clients (`casttube`, `pyytlounge`, `ytcast`) as indirect evidence of how YouTube casts. Nothing official from Spotify or YouTube on this.
- This repo at `origin/main` 059aa66 (PR #150 merged), and `docs/testing/cast.md`.

## Problem and goals

On a real phone and a Google speaker: the owner casts a story, locks the phone and opens the app about 15 minutes later. By then the story has ended on the speaker, and its queue may have moved on to the next story. The app shows Play, not the speaker's state, and still does after more than 60 s in the app. Tapping Play plays the story on the phone while the speaker is (or was) playing. The owner had to stop the speaker by voice and reconnect. PR #150 added a rejoin on wake, gated on a fresh discovery sighting and a status-text match, and made Play play on the phone when unsure. It was tested only against fakes and did not fix the field case (#149, build 49).

**The owner's bar (success criteria).** It should behave like Spotify. After the phone has been locked, or the app in the background, for 20 minutes or more, switching back:

1. shows at once that the app is still casting, and roughly where it is in the story;
2. confirms the speaker's real state soon after (target: p50 within 2 s, p95 within 5 s, to be measured);
3. makes Pause, Play, Next and seek act on the speaker;
4. never plays on the phone while the speaker plays our queue, unless the user picks "Play on this phone";
5. never stops, pauses, replaces or loads over media another sender put on the speaker. This safety rule from PR #150 stays.

**Non-goals.** Controlling the speaker from the lock screen or CarPlay while the phone stays locked. This does not work reliably today either (see Known/Inferred/Unknown). Multi-room groups. Moving off the Default Media Receiver in this change (option D is a later phase).

## Context: what exists today

- **Background mode.** `UIBackgroundModes` = `audio` (`App/Info.plist`, key `UIBackgroundModes`).
- **Cast setup** (`App/Sources/Cast/CastController.swift:21-42`). Default Media Receiver. `GCKLogger` is fully off (`:24-25`) because media URLs carry the audio key. `options.suspendSessionsWhenBackgrounded = false` (`:30`). `launchOptions = GCKLaunchOptions(relaunchIfRunning: false)` (`:39`). This setting has been there since the initial commit 8191e7c, and no later commit gives a reason (`git log -S`). `docs/testing/cast.md` 8b already calls out the contradiction, but the A/B test it describes has not been run.
- **Local audio while casting.** Once the story is on the speaker, the model calls `hooks.deactivateLocalAudio` (`Packages/MWPKit/Sources/MWPKit/Cast/CastSessionModel.swift:809, 942, 950, 1342`; wired at `App/Sources/AppContainer.swift:405`). That calls `AudioSessionController.deactivateIfIdle` (`Packages/MWPKit/Sources/MWPKit/System/AudioSessionController.swift:189-209`), which hands the playback session back to other apps. `activate()` does nothing while the engine's player is remote (`:107-110`). The only audio session left is the quiet `.ambient` volume watch (`:135-167`). It is wanted only while `isAvailable && isForeground` (`Packages/MWPKit/Sources/MWPKit/Cast/CastVolumeModel.swift:122`; `isForeground` is set from `scenePhase` in `App/Sources/Views/RootView.swift:67-69`), and it is released when that goes false (`AppContainer.swift:424-440`).
- **Receiver queue.** The receiver gets up to 50 stories that auto-advance, explicitly because "with the app suspended (phone locked) the speaker still goes on" (`Packages/MWPKit/Sources/MWPKit/Cast/RemoteQueue.swift:4-6`). The code already assumes the app is suspended during a lock.
- **Wake path** (`CastSessionModel.swift:643-662`, `foregrounded()`):
  - `.connected`: `castPlayer.resync()` (`Packages/MWPKit/Sources/MWPKit/Playback/CastAudioPlayer.swift:381-392`) asks for status and meanwhile applies the SDK's *cached* `liveStatus`.
  - `.suspended`: waits for the SDK.
  - `.idle`: `rejoinOnWake()` / `runWakeRejoin` (`:693-772`) runs a discovery rescan, then decides by `wakeVerdict` (`:674-683`): fresh sighting + busy + status text equal to the recorded one → automatic `startSession`; otherwise idle → "stopped", or unknown → Reconnect offer. Play, Next and the lock screen play on the phone unless that verdict is "join".
- **Logging today.** `Logger(subsystem: "MagicWoods", category: "cast")` in `CastController` and `GoogleCastBridge`, and `Logger(subsystem: "MWPKit", category: "cast")` in the model. Decision lines are mostly `.error`; "session started or resumed" and "came to the front…" are `.info`. `didFailToStartCastSession` drops its error (`CastController.swift:188-193`). Nothing logs lifecycle timing, the SDK's `connectionState`, or the age of the cached media status. No device log of the failure has been captured (#149 comment).

## Q1. What happens when the phone locks while casting

The sequence below is the most likely one. Each step is marked with how certain it is.

1. **Casting.** The playback audio session is inactive (handed back, above). While the app is in front, only the silent `.ambient` volume-watch session is active. *(Verified in code.)*
2. **Lock.** `scenePhase` goes to `.background`, so `isForeground` becomes false, `wantsHardwareButtons` becomes false and the `.ambient` session is released (`releaseVolumeWatch`, `setActive(false)`). The app now has no active audio session and plays nothing. *(Verified in code.)* Even if `.ambient` were still active it would not help: background audio needs audible playback.
3. **iOS suspends the app.** Apple: "When the UIBackgroundModes key contains the audio value, the system's media frameworks automatically prevent the corresponding app from being suspended … As long as it is playing audio or video content … the app continues to run in the background. However, if recording or playback stops, the system suspends the app" (retired App Programming Guide, Background Execution, 2017). The current page says "Typically, an app is in a suspended state when it's in the background" unless a background mode applies ("Configuring background execution modes"). So the `audio` mode does nothing for us while casting. *(Rule verified in the docs. That it happens to this app, and how fast, is likely but not yet observed. Step 1 of the instrumentation plan confirms it from `runningboardd`.)*
4. **The SDK is not told.** With `suspendSessionsWhenBackgrounded = NO`, the SDK keeps the session as "connected" when the app goes to the background. The header limits that setting to "applications that are able to maintain network connections indefinitely while in the background" (`GCKCastOptions.h:92-100`), which this app is not. *(Verified: header and code.)*
5. **The receiver drops the phone.** A frozen process answers no Cast heartbeats. The Web Receiver closes "an idle sender connection" after `maxInactivity`, "Default value is 10 seconds" (`CastReceiverOptions` reference). The design checklist says that after an implicit disconnect "the Web Receiver should keep playing". The 50-story queue goes on by itself, which explains why the speaker was on another story 15 minutes later. *(Receiver behaviour is from the docs. That the Default Media Receiver uses the default `maxInactivity` is inferred.)* iOS may also tear down a suspended app's sockets: "The system may tear down socket connections while your app is suspended for any number of reasons" (retired guide). *(Docs.)*
6. **Wake.** The SDK holds a session whose socket is dead. What it does next is **unknown**. It could report `didSuspendCastSession` with `networkError` and then resume, end the session with an error, or stay "connected" for a while with a 15-minute-old cached media status. Each outcome drives a different branch of `foregrounded()`:
   - **Stale "connected".** `resync()` shows the cached status, and `requestStatus` goes nowhere until the SDK notices.
   - **Suspended then resumed.** This is the documented path.
   - **Ended with an error.** The app takes the `.idle` → `rejoinOnWake` branch. Its gate needs a fresh discovery sighting *and* an exact status-text match, neither of which has been seen on a device. So the likely outcome is an offer, or "stopped", with Play going to the phone. That matches the field report (Play played on the phone).
7. **Or the app was killed.** With 15+ minutes suspended, jetsam may have ended the process, and the wake is then a cold launch. That uses the SDK's resume-after-relaunch path (`CastController.swift:69-76`) and the resume marker. *(Possible, not observed. The plan logs cold versus warm launch.)*

**On the hypothesis.** Half of it holds. Deactivating the local session does leave the app with nothing to keep it running, so iOS suspends it (likely). But deactivating is right, and is the only compliant choice: see Q2 and Q3, option A. The defect is elsewhere:

- The app runs with a Cast setting (`suspendSessionsWhenBackgrounded = NO`) whose documented precondition it does not meet. This takes it off the SDK's designed suspend-and-resume path and onto a dead-socket path the SDK documents nowhere.
- The wake is then decided by home-grown inference (sightings plus status text) that has been tested only against fakes.

Google's own sample is suspended in the background too, and the SDK's designed path handles that case.

**A caveat to test, not assume.** The iOS sender 4.6.1 release note reads: "Fixed a problem where backgrounded Cast sessions are suspended for applications that allow background execution". This suggests the SDK may skip suspending on background for apps that declare a background mode such as `audio`, even with `suspendSessionsWhenBackgrounded = YES`. If so, flipping the flag alone changes nothing for this app, and the app has to suspend the session itself (option B, step 1b).

## Q2. How others keep or restore cast state

- **Google's sample (CastVideos-ios).** It uses default options (`suspendSessionsWhenBackgrounded` stays YES) and declares **no** `UIBackgroundModes` (verified in its `AppDelegate.swift:69-77` and `Info.plist`). It is suspended in the background like any app. The SDK suspends the session when the app goes to the background, and resumes it when the app comes back. The SDK's media controller UI then reflects the remote media client's status. This is Google's documented model: "The framework automatically suspends sessions when the sender app is going into the background and attempts to resume them when the app returns to the foreground (or is relaunched after an abnormal/abrupt app termination while a session was active)" (iOS integration guide). `GCKSessionManager.h:26-31` says the same, and adds that it "will wait for a short time for the device provider … to discover that device again".
- **Google's requirement.** Under "Resumes cast" (Required), the sender "should restore its connected state after an implicit disconnect". The receiver keeps playing, and the sender reconnects when it restarts if the receiver session is still active. Google's guidance is to **resume** a session, not keep it alive. Google documents no "stay connected in the background" technique beyond the flag above and its precondition.
- **YouTube** *(inferred)*. YouTube does not depend on the Cast socket for state. The open-source clients show the phone getting a "screen id" over a YouTube-specific Cast namespace (MDX), then talking to the TV through YouTube's cloud "Lounge" session with a lounge token. The phone can be suspended and re-sync from the cloud on wake.
- **Spotify** *(inferred, weakest evidence)*. On Cast speakers Spotify uses Spotify Connect. The speaker streams from Spotify's servers and the app acts as a remote. Spotify's playback state lives in Spotify's backend, so on wake the app reads it from the cloud. Nothing here shows Spotify keeping its process alive while casting. Step 6 of the plan checks this on the owner's phone in about 25 minutes.
- **App Store compliance.** Guideline 2.5.4: "Multitasking apps may only use background services for their intended purposes: VoIP, audio playback, location, task completion, local notifications, etc." Apple's guide: "Apps that play audio content in the background must play audible content and not silence." The SDK's default (suspend, then resume) is compliant. Keeping the process alive with silent audio while the sound plays elsewhere is not.

**The takeaway for the owner's bar.** Spotify and YouTube look instant on wake because an authority they can reach at once holds the state, not because their phone's connection survived. For us that authority is the receiver, reached through the SDK's resume. Showing the last known state at once and confirming it in a second or two is how we get the same feel.

## Options considered

| | A. Keep the app alive (silent audio while casting) | B. Resume-first: the SDK's suspend and resume, plus a simple wake model | C. Keep `NO`, patch the wake path | D. Custom Web Receiver (own app id), then B on top | E. Cloud-held state (Spotify-like) |
|---|---|---|---|---|---|
| How | `.playback` + `mixWithOthers`, looping silence while the story is on the speaker | Let the SDK suspend at background (flag YES, or an explicit `suspendSessionWithReason:` if 4.6.1 skips it). On wake show the last known state at once, hold commands until `didResume` + first status, else a clear Reconnect | On wake, probe `requestStatus` with a deadline; on silence force a suspend to make the SDK reconnect; keep PR #150's gates | Host a CAF receiver; "ours" = our application id; queue and sleep timer on the receiver | D, plus the receiver posting state to our backend; the phone reads it on wake |
| Meets the bar | Yes, while it works | Likely (resume time to measure) | Maybe | Same as B, with fewer "is it ours?" questions | Yes, even before the SDK reconnects |
| Cost | Small (1-2 days) | Medium (2-4 days, mostly deleting code) + device runs | Medium; adds to an already complex model | High: hosting, Cast console registration, device registration, a receiver codebase | Highest: D + backend API + receiver auth |
| App Store risk | **High** (2.5.4; "must play audible content and not silence") | None (Google's default) | None | None | None |
| Battery | Worst: audio I/O stays running all night (size unmeasured) | Best: fully suspended | Same as B | Same as B | Same as B + receiver traffic |
| Side effects | `mixWithOthers` gives up Now Playing; without it, other apps are interrupted (conflicts with Spotify handback, #124) | Lock-screen control of the speaker while locked still unsupported (as today) | Stays on an undocumented SDK path | New moving part to deploy and keep working | Privacy surface: listening state in the cloud |
| Fails safe? | Connection never drops; if killed, same as today | SDK resume only rejoins *our* receiver session; nonce gate; never an automatic `startSession`; held commands are dropped, never turned into local playback | Depends on how the SDK behaves with a half-open socket (unknown) | Best: our app id makes "ours" unambiguous | As D |
| Reversible | Yes | Yes (a flag and a model branch) | Yes | Hard to undo once shipped | Hard |

A background task (`beginBackgroundTask`) only buys about 30 s, and VoIP or other modes would be misuse. Neither meets a 20-minute bar, so both are out. The iOS 16 AVRouting / Media Device Discovery extension route was not investigated (it is an entitlement-gated, different protocol integration).

## Decision

**Phase 0 (now, before any build): capture one device reproduction** (plan below), on the current TestFlight build and then on an A/B diagnostics build. This confirms or rejects the Q1 sequence and picks between B and C.

**Phase 1: option B, "resume-first"**, unless Phase 0 says otherwise. It is Google's designed and documented path, the one their sample ships. It is compliant, uses no battery, and lets us delete most of PR #150's wake machinery (sightings, status-text recording, automatic join), which never ran on a device.

**Phase 2 (only if needed): option D.** Use it if devices show that "is this media ours?" is still ambiguous after B, for example another sender using the Default Media Receiver, or SDK resume often failing while our receiver session is still running.

**What we give up.** Under B, lock-screen and CarPlay control of the speaker *while the phone stays locked* still depends on the app being woken and reconnecting, as it does today. Spotify's cloud state (E) would solve that, but at a cost out of proportion for this app.

**What would change the decision:**

- If Phase 0 shows that the SDK resumes reliably under NO, and the failure was only the model's gate: then C-lite. Keep the flag, delete the gate, apply the same wake model.
- If neither the flag nor an explicit suspend leads to an automatic resume after a lock: then the app starts the resume itself. On wake, call `startSession` on the recorded device. This is still only on our recorded session and device, with the nonce gate.
- If resume repeatedly fails while our receiver runs: then D.

## Design (option B)

1. **Suspend on background, the SDK's way.**
   - 1a. In `CastController.setUpContext`, remove `options.suspendSessionsWhenBackgrounded = false` (the default is YES) and rewrite the comment.
   - 1b. *Only if Phase 0 shows that the SDK does not suspend this app at background under YES* (the 4.6.1 behaviour): when the scene goes to the background with a connected session, call `sessionManager.suspendSession(with: .appBackgrounded)`. Skip this while CarPlay is connected; the CarPlay rules come from test 8b.3.
   - The existing `didSuspendCastSession` handler (`CastController.swift:234-248`) already freezes the player and marks the session resumable.
2. **Keep discovery available for the resume.** The SDK waits for the device to be rediscovered before it reconnects. Keep `ensureDiscovery()` whenever a session exists or was suspended (today's behaviour). Delete `rescan()` / `rescanFinished()` and the passive-scan toggling once the wake gate is gone.
3. **Wake model.** It replaces `wakeVerdict`, `rejoinOnWake`, the automatic join and status-text recording. It runs from `noteAppForegrounded()` whenever a session is connected or suspended, or the resume marker is within `resumeWindow`:
   1. **At once (first frame): provisional state.** Show "Casting to <device>" in a *syncing* style, with the last known story and position. If the last status was *playing*, project it forward through the queue using the stored item durations and the wall-clock time since that status. A paused or finished status is shown as it was. Controls stay visible, but a tap is **held**: it is neither sent to the speaker nor played on the phone.
   2. **SDK connected** (`hasConnectedCastSession`): call `requestStatus`. A status within **T1 = 3 s** replaces the provisional state. No answer in T1 means the socket is stale: suspend the session (`suspendSessionWithReason:.networkError`) so the SDK reconnects, and go to step iii. Whether the SDK accepts and auto-resumes this suspension has to be verified in Phase 0b.
   3. **SDK resuming** (`willResume` seen, or `connectionState == .connecting`): wait for `didResume` and its first status, up to **T2 = 12 s** from the wake.
   4. **First status after resume:**
      - The queue carries our nonce: follow it. Run the held command against the speaker, unless it is stale: a held Play when the speaker is already playing is a no-op.
      - The media is not ours: detach without ending the session (PR #150's rule, kept as is). The story comes back paused, with the notice "<device> is playing something else".
      - Nothing is loaded, or the receiver has ended or failed: "<device> stopped." The story is here, paused.
   5. **Session ended, resume failed, or T2 elapsed:** show "Lost connection to <device>. It may still be playing." The primary action is **Reconnect**; the secondary is **Play on this phone**. Held commands are **dropped** and the notice says so. They never turn into local playback. That conversion was the field failure.
   6. **Reconnect** is consent. It calls `startSession(deviceID)`, which joins a running Default Media Receiver because `relaunchIfRunning` is NO, then applies the same nonce rule. Joining a busy speaker whose media is not ours keeps the existing confirmation ("This replaces what's playing there").
4. **Persisted snapshot.** So that step 3.i works after a cold launch, save on every status, and at background, the last status: episode id, position, player state, wall-clock time, and the queue's episode ids and durations. Save it next to the existing resume marker and queue nonce (`UserDefaultsCastResumeMarker`). It holds no URLs and no key.
5. **Commands from the background** (lock screen, CarPlay) while the session is suspended: held for at most `commandHold` (8 s), then dropped with the notice, never played on the phone. Today's L1 rule plays on the phone after about 8 s. This design changes that, consistent with criterion 4.
6. **What is deleted.** `CastSightings` status-text recording and the sighting verdict, `recordSpeakerStatusText`, `WakeVerdict`, `rescanSpeakers` / `rescanFinished` hooks, automatic join, and the "Play plays on the phone when unsure" rule. **Kept:** the nonce gate (`RemoteSessionGate.carriesOurNonce`), the not-ours detach, Stop/Disconnect semantics and the relaunch adoption rules.

**Interfaces.** `CastSessionModel.Hooks` loses `speakerSighting`, `rescanSpeakers` and `rescanFinished`. It gains `connectionState: () -> CastConnectionState` (mirroring `GCKConnectionState`), `suspendForReconnect: () -> Bool` and `lastSnapshot` / `saveSnapshot`. `State` gains a `syncing(deviceName:)` presentation (or `connecting` with a reason). The views show "Syncing with <device>…" and the held-command spinner.

**Errors.** Every SDK failure callback logs its domain and code (`didFailToStartCastSession` included) and ends in either the provisional state being confirmed, or step 3.v. No path ends silently on Play.

## Security

- **Trust boundaries.** The local network: any device on it can advertise as a Cast receiver, and any other sender (a family phone, a guest) can control the same speaker. The receiver's media status is untrusted input: it is parsed for the nonce and the player state only.
- **The owner's safety rule.** Nothing automatic ever starts a session. Only the SDK's resume of *our* session (same session, same device) and an explicit Reconnect do. Media without our nonce is never followed, paused or ended. A held command is dropped, not redirected.
- **Secrets.** Media URLs carry the audio key. `GCKLogger` stays off in shipped builds. The Phase 0b diagnostics build sends SDK logs through a `GCKLoggerDelegate` that redacts every `http(s)://…` substring before logging, behind a hidden switch that is off by default. New `os_log` lines log only booleans, enums, counts and durations with `privacy: .public`: no names, URLs, ids or status text. Captured log files stay on the owner's Mac and are not attached to issues unless filtered (the plan's grep filters keep only our lines).
- **Option A rejected** partly as a compliance risk. Option D (later) would add a public HTTPS receiver page: no secrets in it, CSP, and the same key handling as today.

## Performance and operations

- **Budgets** (to be confirmed by Phase 0 timings):
  - Provisional state on the first frame after foreground.
  - Confirmed state p50 ≤ 2 s, p95 ≤ 5 s.
  - Give-up at 12 s.
- **Battery.** B adds nothing while locked; the app is suspended, as today.
- **Observability.** Phase 0b's notice-level lines stay in the product: they are cheap and log no names. A later device report then always says which path ran.
- **Rollout.**
  - A TestFlight build, with the device runs in `docs/testing/cast.md` 8b/8c rewritten for this model.
  - Release only after the 20-minute lock case passes 3 out of 3 runs on the family speaker, plus the not-ours cases (YouTube or Spotify started during the lock: left untouched).
- **Rollback.** Revert the flag and the model branch. No data or migration is involved.

## Test strategy

- **Unit tests** (`make kit-test`), `CastSessionModel` against `FakeRemoteMedia` / the Rig, one test per wake branch:
  - connected, with a status within T1;
  - connected and silent, leading to a suspend, a resume and our status;
  - resumed with not-ours media (no end, no load);
  - resumed with nothing loaded or ended ("stopped");
  - ended, or T2 elapsed (Reconnect offered; the held Play is dropped and the engine never starts locally);
  - a cold launch with a snapshot (provisional state projected across a queue boundary);
  - Reconnect consent onto ours, onto nothing, and onto not-ours busy media (the confirmation is shown).
  - The fake must model "SDK says connected, receiver gone" (a stale cached status, `requestStatus` unanswered). That is the case no test covers today.
- **Projection.** A pure function from snapshot and elapsed time to the provisional story and position, table-tested: mid-story, across one and several items, past the queue's end, paused and finished.
- **Device.** The Phase 0 protocol, then `docs/testing/cast.md` 8c (rewritten) and 8b's A/B. Each run records the log lines below.

## Instrumentation plan (Phase 0)

**0a. No build, today, on the current TestFlight build.** This confirms suspension and the path the model takes, using lines that already exist.

1. Plug the phone into the Mac and trust it. **Launch the app from the Home Screen, not from Xcode**: an attached debugger keeps the app from being suspended (well known; not re-verified here).
2. Start a raw capture before casting:

   ```sh
   idevicesyslog --no-colors -o ~/Desktop/cast-0a.log
   ```

   `idevicesyslog` relays default-level messages and above. It is unknown whether it also relays `.info`. If you want the `.info` lines ("session started or resumed…", "came to the front…") as well, also stream in Console.app: select the iPhone, then Action > Include Info Messages, search `process:MagicWoodsPlayer`, and save when done.
3. Reproduce, writing down the wall-clock time of each step:
   - **T0**: cast a story with at least two stories after it.
   - **T0+1 min**: lock.
   - Wait **20 min**.
   - Unlock and open the app. Do nothing for 60 s, and note what the player shows at about 0, 5, 15 and 60 s.
   - Tap Play once, and note where it plays.
   - Stop the capture (Ctrl-C).
4. Filter (process names are as `idevicesyslog` prints them; the bundle id is `APP_BUNDLE_ID` in the `Makefile`):

   ```sh
   grep -E 'MagicWoodsPlayer' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-app.log
   grep -i -E 'runningboardd.*magicwoodsplayer|magicwoodsplayer.*(suspend|socket|jetsam|memorystatus|terminat)' ~/Desktop/cast-0a.log > ~/Desktop/cast-0a-os.log
   ```

5. **What to read:**
   - **Suspension.** `runningboardd` lines for our process around the lock: a state change to suspended and any "Shutdown sockets" line, and how many seconds after the lock they come. *(The exact wording varies by iOS version: match on the bundle id.)* Kernel `memorystatus` / jetsam lines show whether the process was killed during the lock.
   - **The SDK's path at wake**, from our existing lines: "session suspended, reason N" (1 = app backgrounded, 2 = network error, 3 = not reachable, 4 = app terminated); "session ended with an error: domain … code N"; "session ended: … lost true/false"; "lost speaker is idle" / "not joining it, offering to reconnect" / "discovery has not seen the lost speaker again" / "joining the lost speaker"; "speaker not followed: …".
   - **A cold launch.** The process id in the app lines differs before and after the lock.
6. **Optional, about 25 min: how Spotify does it.** Cast from Spotify, lock for 20 minutes with the same capture running, and grep `runningboardd` for Spotify's process. If Spotify is suspended like us, its instant state comes from its cloud, not from a kept-alive socket, which confirms Q2's inference.

**0b. Diagnostics build (one small PR, then A/B).** Add these, all with `privacy: .public` and no names, URLs or ids:

- **`MagicWoods` / `cast-diag`, all at `.notice`** (so `idevicesyslog` relays them):
  - **`launch`**: application state at launch (active/background); whether the SDK already holds a session; the age of the resume marker in seconds.
  - **`bg enter`** / **`fg enter`**:
    - casting flag;
    - SDK `connectionState` (0-3);
    - `hasConnectedCastSession`;
    - `remoteMediaClient.connected`;
    - cached `mediaStatus.playerState` and its age in seconds since the last `didUpdateMediaStatus`;
    - `discoveryActive`;
    - the number of known devices and whether the session's device is among them;
    - audio session flags (`isActive`, `isWatchingVolume`);
    - `UIApplication.backgroundTimeRemaining` (at background only);
    - seconds away (at foreground only).
  - **`bg tick`** every 10 s while in the background. The last tick dates the suspension from inside the app.
  - **`fg snapshot +1/+3/+10/+30/+60 s`**: the same fields as `fg enter`, plus the model's `state` and what the play button shows.
  - **`sdk <callback>`** for every `GCKSessionManagerListener` callback, with the suspend reason or error domain and code. This includes `didFailToStartCastSession`, which today drops its error.
  - **`status`** for every `didUpdateMediaStatus`: player state, idle reason, whether it carries our nonce, and the index of the current item in our queue.
  - **`model <old> -> <new>`** for each `CastSessionModel.state` transition.
- **`MagicWoods` / `gck`, at `.notice`**: SDK internal logs through a `GCKLoggerDelegate`, with URLs redacted, minimum level Info, behind a hidden switch that is off by default. Delegate-side filtering keeps messages that match `session|socket|heartbeat|resum|suspend|reconnect|disconnect|device`.
- **A/B switch.** A hidden setting read at launch selects `suspendSessionsWhenBackgrounded` YES or NO, so both runs use one build. Otherwise, two Debug builds as `docs/testing/cast.md` 8b says.

Run the 0a protocol once with NO and once with YES, using the same speaker and a 20-minute lock. Capture with:

```sh
idevicesyslog --no-colors -p MagicWoodsPlayer -m cast- -o ~/Desktop/cast-0b-NO.log
```

Then run the 0a command again (unfiltered) for the `runningboardd` lines. As a backstop, after the run take `idevicesyslog archive ~/Desktop/cast-0b.tar --age-limit 3600`, unpack it and open it with `log show --archive <dir> --info --predicate 'subsystem == "MagicWoods" OR subsystem == "MWPKit"'`. Whether this archive holds `.info` lines from 20 minutes earlier is unknown.

**How to read the results:**

| Observation | Means | Next |
|---|---|---|
| `bg tick` stops within about 30 s of `bg enter`; `runningboardd` shows suspended | Q1 steps 2-3 confirmed | — |
| With NO, `fg enter` shows `connectionState` = 2, `rmc.connected` true and a status age of about 1,200 s, then nothing for 10 s or more | A stale "connected" session: the wake path read a dead socket | B (or C-lite with the forced suspend) |
| With NO, `sdk didSuspend reason 2` then `didResume` within a few seconds | The SDK recovers; the failure is the model's gate | C-lite: keep NO, replace the gate with the wake model |
| With YES, `sdk didSuspend reason 1` at background, and `willResume` / `didResume` plus `status ours` within 5 s of foreground | The designed path works | B, step 1a only |
| With YES, no suspend at background (the 4.6.1 rule) | The flag does nothing for an `audio`-mode app | B with step 1b (explicit suspend) |
| `didResume` arrives but the first status is not ours or idle while the speaker audibly plays our story | A nonce or receiver-state problem | Investigate before building; D becomes more attractive |
| The process id changes / jetsam line | A cold launch | The relaunch path and the snapshot (design step 4) are mandatory |

## Known / Inferred / Unknown

**Known (verified this session):**

- The app declares background `audio`.
- While casting, the playback session is handed back; the `.ambient` watch runs only in the foreground.
- `suspendSessionsWhenBackgrounded = NO`; `GCKLogger` is off.
- The SDK header limits NO to apps that can hold network connections indefinitely in the background.
- Apple's rule: background audio keeps an app running only while it plays or records audible content.
- 2.5.4 limits background services to their purpose; Apple says background audio "must play audible content and not silence".
- `maxInactivity` defaults to 10 s.
- Google's sample uses the default YES and no background modes.
- Google requires "Resumes cast" after an implicit disconnect.
- SDK 4.8.6 is current.
- No device log of the failure exists yet.

**Inferred:**

- iOS suspends this app within seconds to about 30 s of the lock while casting.
- The Default Media Receiver drops the frozen sender after about 10 s and keeps playing.
- The field failure went through the `.idle` → sighting/status-text gate, or a stale "connected" branch.
- YouTube and Spotify keep their state in the cloud rather than keeping the phone connected.
- SDK 4.6.1 may skip the background suspension for apps with a background mode.
- An attached debugger prevents suspension.

**Unknown (each one is answered by the plan):**

- Which SDK callback, if any, follows a wake under NO, and after how long.
- Whether the SDK suspends this app at background under YES.
- Whether a suspension the app asks for (`suspendSessionWithReason:`) is auto-resumed on foreground.
- SDK resume latency after 20+ minutes, and its success rate when our receiver session still runs.
- Whether the process was jetsammed during the field lock.
- Whether `idevicesyslog` relays `.info`.
- Whether lock-screen or CarPlay commands wake the suspended app at all while casting (test 8b.3).
- How CarPlay's scene affects the SDK's idea of "background".

## Task breakdown

1. **Phase 0a device run.** Owner, about 30 min; no code. Output: the two filtered logs and the timings noted on #149.
2. **Diagnostics PR (0b).**
   - Files: `App/Sources/Cast/CastController.swift` (listener logging including the failure error, `cast-diag` snapshots, the redacting `GCKLoggerDelegate` behind a hidden switch, the A/B flag read at launch), `App/Sources/Cast/GoogleCastBridge.swift` (`status` lines, status age), `App/Sources/Views/RootView.swift` / `AppContainer.swift` (`launch`, `bg enter` / `fg enter`, `bg tick`, timed snapshots), and `Packages/MWPKit/Sources/MWPKit/Cast/CastSessionModel.swift` (state-transition line).
   - Tests: a unit test that the URL redactor strips `http(s)://` substrings; `make kit-test`, `make app-build`.
3. **Phase 0b A/B device runs** (NO and YES), read with the table above. A decision note goes on #149.
4. **Wake model (option B) in `CastSessionModel`**: the provisional state, held commands, T1/T2, and the Reconnect / Play-here notice. It replaces `wakeVerdict` / `rejoinOnWake`. Tests: the unit list above, and an extended `CastRejoinTests` (or a new `CastWakeModelTests`). Run `make kit-test` twice and `make kit-lint`.
5. **Snapshot and projection.** `UserDefaultsCastResumeMarker` (or a sibling) plus a pure `CastProjection`. Table tests.
6. **SDK config and adapter.**
   - The flag (step 1a; step 1b only if 0b requires it), with the CarPlay guard.
   - Hooks: `connectionState`, `suspendForReconnect`.
   - Delete the sighting, status-text and rescan code in `CastSightings.swift` / `CastController.swift`.
   - Run `make app-build` and the UI smoke test.
7. **Views.** "Syncing with <device>…", the held-command spinner, and the Lost-connection notice with Reconnect / Play on this phone. Snapshot or UI test of the three states.
8. **Docs.** Rewrite `docs/testing/cast.md` 8b/8c for the new model, and remove the status-text procedure (8c.8b) and the L1 play-on-phone rule.
9. **TestFlight**, then the owner's device runs: three 20-minute locks plus the not-ours cases. Close #149 only after these pass.

## Open questions (need a human decision)

1. **Held commands that time out.** This design drops them with a notice rather than playing on the phone (it reverses PR #150's "Play plays on the phone when unsure"). Recommended: drop. Confirm.
2. **Lock-screen and CarPlay control while locked.** Accept as out of scope for this change, as recommended, or require it? Requiring it pushes towards option E.
3. **Diagnostics in a TestFlight build.** Recommended: ship the hidden SDK-log switch (default off, URLs redacted) in one TestFlight build so the owner can capture without Xcode. Confirm that this is acceptable given the audio key in media URLs.

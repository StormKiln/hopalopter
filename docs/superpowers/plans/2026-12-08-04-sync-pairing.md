# MagicWoodsPlayer Plan 4 — Sync Client & Device Pairing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Devices join the family by QR/link, sync profiles, places and listens through the Plan 2 API, and stream/download audio from the CDN with the key they receive — proven end to end against a **local** copy of the backend (no AWS needed until deploy).

**Architecture:** MWPKit gains a `Sync` module: `PairingLink` (parse `mwp://pair?...`), `SyncCredentialsStore` (Keychain), `SyncAPI` (HTTP client for `docs/sync-wire-contract.md`), and `SyncEngine` (outbox upload → change pull → apply, cursor, backoff, quarantine). Device id becomes a provider so pairing can switch to the server-issued id without rebuilding the container. A `NetworkContentEndpointProvider` serves `cdnBase` + `audioKey` from the credentials. The backend gets a local harness: moto server + a stdlib HTTP adapter around the Lambda handler + a key-checking static CDN for DevContent.

**Tech Stack:** Swift 6.4, SwiftUI, URLSession, Network (NWPathMonitor), VisionKit/AVFoundation QR scanning, CoreImage QR generation, Keychain; Python 3.13 (`moto[server]`) for the local backend.

**Spec:** `docs/superpowers/specs/2026-12-07-magicwoodsplayer-design.md` §6, §7, §16. **Contract (binding):** `docs/sync-wire-contract.md` (HTTP API, error codes, gateway errors, Client requirements, Limits). Carry-forward requirements: GitHub issue #4 comment.

## Global Constraints

- Client requirements from the contract are binding: retry 429/500/502/503/504 + network errors with exponential backoff and jitter (base 1 s, cap 60 s); handle gateway `{ "message" }` bodies; decode each change individually and skip undecodable ones while still advancing the cursor; on `invalid_op` / `device_mismatch` quarantine the op at `index` and continue; page while `hasMore`; persist the cursor only after applying the page; upload ≤ 100 ops per request; refresh `audioKey` from every `/sync`; never re-queue server-originated ops; append `?k=` to every CDN URL.
- Device id: before pairing, the local Keychain id (Plan 3); after pairing, the **server-issued** `deviceId` for all new writes. On pairing, every pending outbox op's `deviceId` is rewritten to the server id (ListenEvent `id`s unchanged) before the first upload. The id is read through `DeviceIdProvider` when a recorder or profile write is created; switching happens only with no live recorder (stop/unload first).
- Credentials (`apiBase`, `familyId`, `deviceId`, `token`, `cdnBase`, `audioKey`, `cursor`) live in the Keychain (`afterFirstUnlockThisDeviceOnly`), as one JSON item; never logged; the token never appears in URLs.
- API base must be `https://` except DEBUG builds may use `http://127.0.0.1` / `http://localhost` (ATS `NSAllowsLocalNetworking` in Debug only).
- Sync triggers: launch, foreground, network regained, every 30 s while playing, after pause/stop/story change (engine save points), after any profile edit, manual "Sync now". Never more than one sync in flight; triggers while running coalesce into one follow-up run.
- After a sync applies remote changes: bump app models (`modelsVersion`), call `listenersChanged()` (handles remotely deleted listeners), reload profiles.
- Pairing UI lives behind the Family grown-up gate. Copy: "Connect this device", "Scan the code from a connected phone", "Or type the code", "Add a device", "Scan this code on the new device. It works for 10 minutes.", "Synced just now" / "Synced 3 min ago" / "Waiting for the internet" / "Not connected yet".
- No secrets in git; Makefile targets for every repeatable command.

## Review Focus

1. A sync interrupted mid-page (app killed after applying but before saving the cursor) → next sync re-applies idempotently; no duplicate listens, no lost places. → Task 4.
2. Offline for a day with hundreds of progress ops → uploads in 100-op batches without blocking playback; cursor and outbox stay consistent. → Task 4.
3. Pairing a device that already has local profiles and listens → local data uploads under the new device id and appears on other devices; nothing lost. → Tasks 2, 5, 7.
4. Audio key rotated server-side → next `/sync` returns the new key; catalog/artwork/stream/download URLs use it without re-pairing. → Tasks 4, 5, 7.
5. Revoked device (401) → sync stops, status shows "This device was disconnected", data stays local; re-pairing works. → Tasks 4, 6.

## File Structure

```
backend/src/mwp/localserver.py            # stdlib HTTP adapter → handler (HTTP API v2 events), + key-checking static CDN
backend/tests/test_localserver.py
scripts/backend-local.sh                   # starts moto server, seeds SSM/table, starts API + CDN servers
Packages/MWPCore/Sources/MWPCore/Family/SwiftDataOutbox.swift      # + quarantine(seq:), rewriteDeviceId(to:)
Packages/MWPCore/Sources/MWPCore/Sync/InMemoryOutbox.swift          # same API
Packages/MWPKit/Sources/MWPKit/Sync/{PairingLink,SyncCredentials,SyncAPI,SyncEngine,SyncStatus}.swift
Packages/MWPKit/Sources/MWPKit/Family/DeviceIdProvider.swift
Packages/MWPKit/Sources/MWPKit/Catalog/NetworkContentEndpointProvider.swift
App/Sources/Views/{ConnectDeviceView,AddDeviceView,QRScannerView,SyncStatusView}.swift
App/UITests/SyncEndToEndTests.swift        # runs only when MWP_E2E=1 with the local backend up
```

---

### Task 1: Local backend harness

**Produces:** `make backend-local` (foreground, Ctrl-C stops all) running: moto server on 127.0.0.1:5005; table `mwp-sync` + SSM `/mwp/audio-key` (value `localdevkey…` 32 chars) created; API adapter on **127.0.0.1:8787** routing `POST /pair/redeem|/pair/codes|/sync` into `mwp.handler.handler` with a v2 event (`routeKey`, `requestContext.http.sourceIp` = client address, headers lower-cased, body, isBase64Encoded false); CDN on **127.0.0.1:8788** serving a directory (default `App/Resources/DevContent`) that returns 403 unless `?k=` equals the SSM key, supports `Range` (206). Env for handler: `TABLE_NAME`, `AUDIO_KEY_PARAM`, `CDN_BASE=http://127.0.0.1:8788`, AWS endpoint override to moto. `make family-create-local` prints the family id and a `mwp://pair?code=…&api=http%3A%2F%2F127.0.0.1%3A8787` link + terminal QR.
- [ ] pytest: adapter builds correct events (routeKey, sourceIp, header case), passes status/body/headers back; CDN 403 without key, 200 with key, 206 for Range; full redeem → sync round trip through the adapter (moto in-process).
- [ ] Commit `feat(backend): local API and CDN harness`.

### Task 2: Outbox quarantine & device-id rewrite (MWPCore)

**Produces:** on `SyncOutbox`: `func quarantine(seq: Int) async throws` (marks one row quarantined: excluded from pending, never acknowledged-away, counted) and `func rewriteDeviceId(to newId: String) async throws -> Int` (rewrites `deviceId` in every non-quarantined pending op payload; returns count). Implemented for `SwiftDataOutbox` and `InMemoryOutbox`.
- [ ] Contract tests over both outboxes: quarantine excludes from pending and survives acknowledge(through:); rewrite changes deviceId in profile/progress/state/listen ops and keeps listen ids; quarantined rows untouched.
- [ ] Commit `feat(core): outbox quarantine and device id rewrite`.

### Task 3: Pairing link, credentials, API client

**Produces:**
```swift
public struct PairingLink: Equatable, Sendable { public let code: String; public let apiBase: URL
  public init?(url: URL, allowInsecureLocalhost: Bool) ; public init?(code: String, apiBase: URL) }   // code normalised upper, 6 chars of the contract alphabet
public struct SyncCredentials: Codable, Equatable, Sendable { apiBase, familyId, deviceId, token, cdnBase: URL, audioKey, cursor: Int, lastSyncedAt: Date? }
public protocol SyncCredentialsStoring: Sendable { func load() -> SyncCredentials?; func save(_: SyncCredentials) throws; func clear() }
public struct KeychainSyncCredentialsStore: SyncCredentialsStoring   // via KeyValueSecureStore seam (Plan 3)
public enum SyncAPIError: Error, Equatable { case retryable(String), unauthorized, invalidCode, invalidDeviceName, rateLimited, rejectedOp(index: Int, code: String), badResponse(String) }
public struct SyncResponse: Sendable { applied: Int; changes: [Data /* raw op JSON each */]; cursor: Int; hasMore: Bool; audioKey: String }
public struct SyncAPI: Sendable { public init(session: URLSession = .shared)
  public func redeem(_ link: PairingLink, deviceName: String) async throws -> SyncCredentials   // cursor 0
  public func createPairingCode(_ c: SyncCredentials) async throws -> (code: String, expiresAt: Date)
  public func sync(_ c: SyncCredentials, ops: [SyncOp], cursor: Int) async throws -> SyncResponse }
```
Error mapping per the contract table and gateway shapes (429/5xx/network → `.retryable`; 401 → `.unauthorized`; 400 invalid_op/device_mismatch → `.rejectedOp`; 413 too_many_ops → programmer error `.badResponse`). Bearer token header; JSON bodies encoded with `SyncOp.encoder`.
- [ ] URLProtocol tests for every mapping incl. `{ "message": "Too Many Requests" }`, non-JSON 502, timeout; link parsing (uppercase/lowercase code, bad alphabet, http rejected unless localhost+DEBUG flag, missing api); credentials round trip through a fake secure store; token never in URL.
- [ ] Commit `feat(kit): pairing link, credentials and sync API client`.

### Task 4: Sync engine

**Produces:**
```swift
@MainActor @Observable public final class SyncEngine {
  public init(api: SyncAPI, credentials: any SyncCredentialsStoring, outbox: any SyncOutbox, store: any FamilyStore,
              clock: any WallClock, sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
              jitter: @escaping @Sendable () -> Double = { .random(in: 0...1) })
  public private(set) var status: SyncStatus        // .notConnected, .idle(lastSyncedAt), .syncing, .offline, .disconnected (401), .error(String)
  public var onRemoteChanges: (@MainActor () async -> Void)?
  public var onAudioKeyChanged: (@MainActor (ContentEndpoint) -> Void)?
  public func requestSync(reason: SyncReason)       // coalescing trigger; never overlapping runs
  public func syncNow() async                        // awaits one full run (tests, Sync now)
  public func pair(_ link: PairingLink, deviceName: String) async throws   // redeem → rewriteDeviceId → save creds → syncNow
  public func disconnect()                           // clear credentials (local data kept)
}
```
Run: upload phase — loop `pending(limit: 100)`; POST with current cursor; on success `acknowledge(through: lastSeq)`; on `.rejectedOp(index)` quarantine that seq and retry the batch without it; then apply `changes` one by one (`SyncOp.decoder`; undecodable → skip + count) via `store.apply`; save cursor (+ audioKey, lastSyncedAt) after the page; continue while `hasMore` or outbox non-empty (uploads with empty `ops` page the feed). Retryable → backoff `min(60, 1 * 2^attempt) * (0.5 + jitter/2)` up to 5 attempts then status `.error` and stop (next trigger retries). 401 → `.disconnected`, stop. Remote changes applied → `onRemoteChanges`. Audio key differs → update creds + `onAudioKeyChanged`.
- [ ] Tests with a URLProtocol fake server implementing the contract in memory (ops store with LWW + cursor feed): two-device convergence (two engines, two in-memory stores, same fake server); kill between apply and cursor save (simulate by throwing after apply) → re-run is idempotent (counts unchanged); 250 pending ops → 3 uploads ≤100; rejected op quarantined and the rest delivered; undecodable change skipped and cursor advances; gateway 429 then success with backoff (sleeper records durations); 401 → disconnected; audio key change callback; coalescing (10 triggers during a run → exactly one follow-up run); own ops echoed back are harmless.
- [ ] Commit `feat(kit): sync engine`.

### Task 5: Device-id provider & network content endpoint

**Produces:** `public final class DeviceIdProvider: @unchecked Sendable { init(local: String, credentials: any SyncCredentialsStoring); func current() -> String }` (server id when paired). `PlaybackEngine` and `ProfileService` take `deviceId: @escaping @MainActor () -> String` (read at recorder/profile-write creation). `NetworkContentEndpointProvider(credentials:)` → `ContentEndpoint(cdnBase, audioKey)` when paired else nil; `CatalogStore.reloadEndpoint()` re-asks the provider and refreshes. App provider order: paired → network; else DEBUG → DevContent; else none.
- [ ] Tests: engine/profile writes after switching provider use the new id; no recorder ever has two ids; endpoint provider returns current key after `save`; CatalogStore uses the new key after reload (URLProtocol asserts `k=`).
- [ ] Commit `feat(kit): device id provider and network content endpoint`.

### Task 6: Pairing & sync UI and wiring

**Produces:** Family tab (behind the gate): sync status row (`SyncStatusView`), "Connect this device" (`ConnectDeviceView`: QR scanner via VisionKit `DataScannerViewController` with AVFoundation fallback, paste link, or type code + API from a previously scanned link; device name prefilled from `UIDevice.current.name`, sanitised to the contract rules), "Add a device" (`AddDeviceView`: calls `createPairingCode`, shows QR of `mwp://pair?code=…&api=…` via CoreImage + the code in large letters + countdown; refresh button), "Sync now", "Disconnect this device" (confirm). `mwp` URL scheme registered; `onOpenURL` opens Connect prefilled (gate still applies). Pairing stops playback first (`engine.unload()`), then pairs, then resumes nothing. Wiring: SyncEngine in AppContainer; triggers per Global Constraints (scenePhase, NWPathMonitor, 30 s timer while playing, engine save points via an observation of `current`/`isPlaying` changes, profile edits); `onRemoteChanges` → refresh profiles + `listenersChanged()` + bump models; `onAudioKeyChanged` → `catalog.reloadEndpoint()` + `DownloadResumer` retry. DEBUG Info.plist: `NSAllowsLocalNetworking`. Camera usage string: "Scan the code from a connected phone to join your family."
- [ ] Screenshots (light): family-connected, connect-device, add-device; verify copy and gate.
- [ ] Commit `feat(app): pairing and sync`.

### Task 7: End-to-end against the local backend

- [ ] `make e2e-local` documented in README: starts `backend-local`, `family-create-local`, runs `SyncEndToEndTests` with `MWP_E2E=1` and the pairing link in the environment: app launches with `-UITestFixture` (local profiles Ivy/Theo already exist and Ivy has a listen), pairs via the link (DEBUG launch argument `-PairLink <url>` bypassing the camera), plays a story for a few seconds, pauses → asserts via `mwp-admin`-style query (a small `make local-dump` that prints the family's items as JSON) that Ivy/Theo profiles, progress and the earlier listen (with the server device id) exist on the server; then streams a story not downloaded (asserts CDN request with key succeeded via the CDN server log).
- [ ] Two-device convergence check: second simulator (or second app launch with a fresh fixture) pairs with a new code and shows Ivy/Theo and the same Continue story.
- [ ] Commit `test: local end-to-end sync`.

---

**Done when:** `make backend-test kit-test core-test app-build app-test` pass, `make e2e-local` passes locally, PR merged. AWS deploy (Plan 6 prep) uses the same flows with real `api_url`.

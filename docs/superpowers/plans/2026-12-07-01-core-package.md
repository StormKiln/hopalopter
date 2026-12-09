# MagicWoodsPlayer Plan 1 — Core Package Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A pure-Swift package `MWPCore` holding the catalog model, family data, playback rules, progress/listen recording, the sync outbox wire format, and a SwiftData store — everything the app, CarPlay, Cast and sync later build on, fully unit-tested with no UI, network, or credentials.

**Architecture:** One SPM package at `Packages/MWPCore`, platforms iOS 27 + macOS 27 so `swift test` runs on the Mac. Value types + a `FamilyStore` protocol with an in-memory and a SwiftData implementation sharing one contract test suite. Rules are pure functions; `PlaybackRecorder` is the only stateful coordinator.

**Tech Stack:** Swift 6.4 (strict concurrency), Swift Testing, SwiftData, Foundation. No third-party deps.

**Spec:** `docs/superpowers/specs/2026-12-07-magicwoodsplayer-design.md` (§7 is the heart of this plan)

## Plan series (this is 1 of 6)

1. **Core package** (this plan) — no credentials needed.
2. Backend & content: sync API (Lambda/DynamoDB), CloudFront/S3, Terraform modules, content pipeline — tested locally; deploy waits on AWS creds.
3. App shell: XcodeGen project, branding config, playback engine, downloads, Who's-listening, Home/Collection/Now Playing UI against a fixture catalog.
4. Sync client & pairing: outbox upload, change pull, join/add-device QR flow.
5. CarPlay & Google Cast.
6. Polish (stretch ideas), Apple developer setup, TestFlight.

## Global Constraints

- Swift tools 6.2+, language mode Swift 6, strict concurrency complete; platforms `.iOS("27.0")`, `.macOS("27.0")`.
- No user-visible strings or brand names in `MWPCore` (branding lives in the app, spec §10).
- IDs are `String` slugs from the catalog; never derived from titles (spec §7).
- Listen threshold **0.9** of duration; position save interval **5 s** (spec §7).
- Sequential advance starts at **0**; explicit choice resumes **earliest** saved position among listeners (spec §7).
- Progress merge: last-writer-wins on `updatedAt`; ties broken by greater `deviceId` (lexicographic) — [plan call, deterministic].
- `ListenEvent` is append-only, idempotent by `id`; listen count = event count.
- Formats `m4a` and `mp3` both valid.
- All repeatable commands via Makefile targets.

## Review Focus

1. Scrubbing back and forth across 90% in one play-through must record exactly one listen; a fresh play-through after completion records another. → test in Task 6.
2. Episode with `durationSec == 0` or missing (bad metadata) must never record a listen or divide by zero. → test in Task 6.
3. Two devices write progress with identical `updatedAt` → both converge to the same winner. → test in Task 3.
4. Progress or `ProfileState` referring to an episode no longer in the catalog → `nextEpisode`/continue resolution returns `nil`, no crash. → test in Task 2.
5. Starting playback with an empty listener set is a programmer error → `PlaybackRecorder.init` throws `.noListeners`. → test in Task 6.

## File Structure

```
Makefile                                   # core-test, core-lint targets (more added by later plans)
.github/workflows/ci.yml                   # swift test on macos runner
Packages/MWPCore/Package.swift
Packages/MWPCore/Sources/MWPCore/
  Catalog/CatalogModels.swift              # Catalog, Collection, Season, Episode, AudioFormat
  Catalog/CatalogIndex.swift               # lookups + sequential navigation
  Family/FamilyModels.swift                # Profile, Progress, ListenEvent, ProfileState, Avatar
  Family/FamilyStore.swift                 # protocol + merge rules
  Family/InMemoryFamilyStore.swift
  Family/SwiftDataFamilyStore.swift        # @Model types + store
  Playback/PlaybackRules.swift             # start position resolution
  Playback/PlaybackRecorder.swift          # ticks → progress / listens / state
  Sync/SyncOp.swift                        # outbox wire format (contract with backend, Plan 2)
Packages/MWPCore/Tests/MWPCoreTests/
  Fixtures/catalog.json
  CatalogTests.swift  CatalogIndexTests.swift  FamilyStoreContractTests.swift
  PlaybackRulesTests.swift  PlaybackRecorderTests.swift  SyncOpTests.swift
```

---

### Task 1: Package scaffold + catalog models

**Files:**
- Create: `Packages/MWPCore/Package.swift`, `Catalog/CatalogModels.swift`, `Tests/.../Fixtures/catalog.json`, `Tests/.../CatalogTests.swift`, `Makefile`, `.github/workflows/ci.yml`

**Interfaces — Produces:**
```swift
public enum AudioFormat: String, Codable, Sendable { case m4a, mp3 }
public struct Catalog: Codable, Sendable, Equatable { public var version: Int; public var collections: [Collection]; public var seasons: [Season]; public var episodes: [Episode] }
public struct Collection: Codable, Sendable, Equatable, Identifiable { id, title, subtitle: String?, description: String?, artwork: String?, accentColor: String?, order: Int }
public struct Season: Codable, Sendable, Equatable, Identifiable { id, collectionId, number: Int, title, description: String?, artwork: String?, order: Int, sizeBytes: Int64 }
public struct Episode: Codable, Sendable, Equatable, Identifiable { id, seasonId, number: Int, title, description: String?, durationSec: Double, audioPath: String, format: AudioFormat, sizeBytes: Int64, sha256: String, artwork: String?, order: Int }
extension Catalog { public static func decode(from data: Data) throws -> Catalog }
```

- [ ] **Step 1:** Write `Fixtures/catalog.json`: collection `legends` ("Legends of Magic Woods"), seasons `legends-s1` (order 1) and `legends-s2` (order 2), episodes `legends-s1-e01` "The Pumpkin of Magic Woods (Part I)" (m4a, 900 s), `legends-s1-e02` (m4a), `legends-s2-e01` (mp3); a second collection `tales` with one season/one episode; plus an unknown top-level key `"generatedBy": "x"` and one episode with no `artwork`.
- [ ] **Step 2: Failing tests** in `CatalogTests.swift`:
```swift
@Test func decodesFixture() throws {
  let c = try Catalog.decode(from: fixture("catalog"))
  #expect(c.collections.count == 2)
  #expect(c.episodes.first { $0.id == "legends-s2-e01" }?.format == .mp3)
  #expect(c.episodes.first { $0.id == "legends-s1-e01" }?.artwork == nil)
}
@Test func rejectsUnknownFormat() { #expect(throws: DecodingError.self) { try Catalog.decode(from: json(#"...format "wav"..."#)) } }
```
- [ ] **Step 3:** Run `make core-test` → FAIL (types missing).
- [ ] **Step 4:** Implement models (plain `Codable`, `JSONDecoder` default keys; unknown keys ignored by default). `Package.swift`: library `MWPCore`, test target with `resources: [.process("Fixtures")]`.
- [ ] **Step 5:** Makefile: `core-test: ; cd Packages/MWPCore && swift test`, `core-lint: ; swift format lint -r Packages/MWPCore` (swift-format ships with the toolchain). CI: `macos-latest`, Xcode 27, runs `make core-test`.
- [ ] **Step 6:** `make core-test` → PASS. Commit `feat(core): catalog models`.

### Task 2: CatalogIndex navigation

**Files:** Create `Catalog/CatalogIndex.swift`, `CatalogIndexTests.swift`

**Interfaces — Produces:**
```swift
public struct CatalogIndex: Sendable {
  public init(_ catalog: Catalog)
  public func episode(_ id: String) -> Episode?
  public func season(_ id: String) -> Season?
  public func collection(_ id: String) -> Collection?
  public func collection(forEpisode id: String) -> Collection?
  public func episodes(inSeason id: String) -> [Episode]      // sorted by order
  public func seasons(inCollection id: String) -> [Season]    // sorted by order
  public func nextEpisode(after id: String) -> Episode?       // crosses seasons, stops at collection end
}
```

- [ ] **Step 1: Failing tests:**
```swift
@Test func nextWithinSeason()  { #expect(idx.nextEpisode(after: "legends-s1-e01")?.id == "legends-s1-e02") }
@Test func nextCrossesSeason() { #expect(idx.nextEpisode(after: "legends-s1-e02")?.id == "legends-s2-e01") }
@Test func stopsAtCollectionEnd() { #expect(idx.nextEpisode(after: "legends-s2-e01") == nil) }  // does NOT jump to "tales"
@Test func unknownEpisodeIsNil() { #expect(idx.nextEpisode(after: "gone") == nil); #expect(idx.collection(forEpisode: "gone") == nil) }
@Test func ordersByOrderNotArrayPosition() { /* fixture with shuffled array order → episodes(inSeason:) sorted */ }
```
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement with dictionaries built in `init`. **Step 4:** Run → PASS. **Step 5:** Commit `feat(core): catalog navigation`.

### Task 3: Family models, FamilyStore protocol, in-memory store, merge rules

**Files:** Create `Family/FamilyModels.swift`, `Family/FamilyStore.swift`, `Family/InMemoryFamilyStore.swift`, `FamilyStoreContractTests.swift`

**Interfaces — Produces:**
```swift
public struct Avatar: Codable, Sendable, Equatable { public var symbol: String; public var colorHex: String }
public struct Profile: Codable, Sendable, Equatable, Identifiable { id: String; name: String; avatar: Avatar; sortOrder: Int; updatedAt: Date; deleted: Bool }
public struct Progress: Codable, Sendable, Equatable { profileId, episodeId: String; positionSec: Double; updatedAt: Date; deviceId: String }
public struct ListenEvent: Codable, Sendable, Equatable, Identifiable { id: UUID; profileId, episodeId: String; completedAt: Date; deviceId: String }
public struct ProfileState: Codable, Sendable, Equatable { profileId: String; lastEpisodeId: String; updatedAt: Date; deviceId: String }

public enum Merge {   // pure LWW; used by every store and by the sync client
  public static func wins(_ incoming: (Date, String), over existing: (Date, String)) -> Bool  // later date wins; tie → greater deviceId
}

public protocol FamilyStore: Sendable {
  func profiles() async throws -> [Profile]                       // excludes deleted, sorted by sortOrder
  func upsert(_ p: Profile) async throws                          // LWW
  func progress(profileId: String, episodeId: String) async throws -> Progress?
  func upsert(_ p: Progress) async throws                         // LWW
  func state(profileId: String) async throws -> ProfileState?
  func upsert(_ s: ProfileState) async throws                     // LWW
  func insert(_ e: ListenEvent) async throws                      // idempotent by id
  func listenCount(profileId: String, episodeId: String) async throws -> Int
}
public actor InMemoryFamilyStore: FamilyStore { public init() }
```

- [ ] **Step 1: Failing contract tests** written as a parameterised suite over `[any FamilyStore]` factories (in-memory only for now; Task 7 adds SwiftData):
```swift
@Test(arguments: storeFactories) func olderProgressDoesNotOverwrite(make: StoreFactory) async throws {
  let s = try make(); try await s.upsert(prog(pos: 50, at: t(10), dev: "a")); try await s.upsert(prog(pos: 20, at: t(5), dev: "b"))
  #expect(try await s.progress(profileId: "p1", episodeId: "e1")?.positionSec == 50)
}
@Test(arguments: storeFactories) func equalTimestampTieBreaksByDeviceId(make:) async throws {
  // write (pos 10, t(5), "a") then (pos 20, t(5), "b") → 20; fresh store, reverse order → still 20
}
@Test(arguments: storeFactories) func listenEventsAreIdempotent(make:) async throws {
  let e = event(id: fixedUUID); try await s.insert(e); try await s.insert(e)
  #expect(try await s.listenCount(profileId: "p1", episodeId: "e1") == 1)
}
@Test(arguments: storeFactories) func deletedProfilesHidden(make:) async throws { /* upsert deleted=true newer → profiles() excludes it */ }
@Test(arguments: storeFactories) func countsArePerProfile(make:) async throws { /* p1 2 events, p2 1 event on same episode → 2 and 1 */ }
```
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement `Merge.wins` and the actor. **Step 4:** Run → PASS. **Step 5:** Commit `feat(core): family store + LWW merge`.

### Task 4: PlaybackRules — start position

**Files:** Create `Playback/PlaybackRules.swift`, `PlaybackRulesTests.swift`

**Interfaces — Produces:**
```swift
public enum StartReason: Sendable { case sequentialAdvance, userSelected, startOver }
public enum PlaybackRules {
  /// positions: saved positions for the current listeners (nil = none saved).
  public static func startPosition(reason: StartReason, savedPositions: [Double?], duration: Double) -> Double
}
```
Rules: `.sequentialAdvance`/`.startOver` → 0. `.userSelected` → minimum of non-nil positions, with missing treated as 0 (a listener who never started it → 0, nobody misses anything). Any result ≥ `duration - 5` → 0 (effectively finished).

- [ ] **Step 1: Failing tests:**
```swift
@Test func sequentialAlwaysZero() { #expect(PlaybackRules.startPosition(reason: .sequentialAdvance, savedPositions: [300], duration: 900) == 0) }
@Test func selectedResumesEarliest() { #expect(PlaybackRules.startPosition(reason: .userSelected, savedPositions: [300, 120], duration: 900) == 120) }
@Test func listenerWithNoProgressPullsToZero() { #expect(PlaybackRules.startPosition(reason: .userSelected, savedPositions: [300, nil], duration: 900) == 0) }
@Test func nearEndRestarts() { #expect(PlaybackRules.startPosition(reason: .userSelected, savedPositions: [897], duration: 900) == 0) }
@Test func startOverZero() { #expect(PlaybackRules.startPosition(reason: .startOver, savedPositions: [300], duration: 900) == 0) }
```
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(core): start-position rules`.

### Task 5: SyncOp wire format

**Files:** Create `Sync/SyncOp.swift`, `SyncOpTests.swift`

**Interfaces — Produces** (this JSON is the contract Plan 2's backend implements):
```swift
public enum SyncOp: Codable, Sendable, Equatable {
  case profile(Profile), progress(Progress), state(ProfileState), listen(ListenEvent)
}
```
Encoding: `{"type":"profile|progress|state|listen","data":{...}}`, keys camelCase, dates ISO-8601 with fractional seconds (UTC), UUIDs lowercase. Provide `SyncOp.encoder` / `SyncOp.decoder` static configured coders.

- [ ] **Step 1: Failing tests:** round-trip each case; golden test that `.listen` encodes exactly to a checked-in string `{"type":"listen","data":{"completedAt":"2026-12-07T19:00:00.000Z","deviceId":"d1","episodeId":"e1","id":"…lowercase uuid…","profileId":"p1"}}` (encoder uses `.sortedKeys`); unknown `type` throws.
- [ ] **Step 2–4:** FAIL → implement custom `Codable` → PASS. **Step 5:** Commit `feat(core): sync op wire format`.

### Task 6: PlaybackRecorder — progress, listens, completion

**Files:** Create `Playback/PlaybackRecorder.swift`, `PlaybackRecorderTests.swift`

**Interfaces — Consumes:** `FamilyStore`, `Progress`, `ListenEvent`, `ProfileState`, `SyncOp` (Task 5).
**Produces:**
```swift
public protocol Clock: Sendable { func now() -> Date }
public protocol Outbox: Sendable { func append(_ op: SyncOp) async throws }
public enum RecorderError: Error { case noListeners }
public actor PlaybackRecorder {
  public init(episode: Episode, listeners: [String], deviceId: String, store: any FamilyStore, outbox: any Outbox, clock: any Clock, saveInterval: TimeInterval = 5, listenThreshold: Double = 0.9) throws
  public func tick(position: Double) async throws      // called by the player ~1 Hz and on seek
  public func flush(position: Double) async throws     // pause/interruption/background/route change/CarPlay/Cast end
  public func finished() async throws                  // item played to end
}
```
Behaviour: on `init`, write `ProfileState(lastEpisodeId:)` for each listener. `tick` saves `Progress` per listener when ≥ `saveInterval` since last save (by clock). Crossing `listenThreshold × duration` records one `ListenEvent` per listener, once per recorder (= one play-through); skipped when `duration <= 0`. `finished()` records the listen if not yet recorded and saves position 0 for each listener. Every store write is mirrored as a `SyncOp` to the outbox.

- [ ] **Step 1: Failing tests** (fake clock, `InMemoryFamilyStore`, recording fake outbox):
```swift
@Test func emptyListenersThrows() { #expect(throws: RecorderError.noListeners) { try PlaybackRecorder(episode: e900, listeners: [], ...) } }
@Test func savesForEveryListenerThrottled() async throws { /* ticks at t=0,2,6 → saves at 0 and 6 for p1 and p2; store positions == 6s tick value */ }
@Test func listenRecordedOnceAcrossScrubbing() async throws {
  try await r.tick(position: 820); try await r.tick(position: 100); try await r.tick(position: 850); try await r.finished()
  #expect(try await store.listenCount(profileId: "p1", episodeId: e900.id) == 1)
}
@Test func newRecorderIsNewPlayThrough() async throws { /* two recorders both finishing → count 2 */ }
@Test func zeroDurationNeverRecordsListen() async throws { /* duration 0: tick(500), finished() → count 0, positions saved, no crash */ }
@Test func finishedResetsPositionToZero() async throws { #expect(try await store.progress(profileId: "p1", episodeId: e900.id)?.positionSec == 0) }
@Test func groupListeningCreditsAll() async throws { /* listeners [p1,p2] → both counts 1, both ProfileState.lastEpisodeId == e900.id */ }
@Test func everyWriteHitsOutbox() async throws { /* outbox ops contain .progress for p1,p2 and .listen for p1,p2 and .state for p1,p2 */ }
```
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(core): playback recorder`.

### Task 7: SwiftData store

**Files:** Create `Family/SwiftDataFamilyStore.swift`; Modify `FamilyStoreContractTests.swift` (add factory)

**Interfaces — Produces:**
```swift
@ModelActor public actor SwiftDataFamilyStore: FamilyStore {
  public static func make(inMemory: Bool) throws -> SwiftDataFamilyStore
}
```
`@Model` classes `ProfileRecord`, `ProgressRecord` (unique on `profileId+episodeId` via `#Unique`), `StateRecord` (unique `profileId`), `ListenRecord` (unique `id`). All writes go through `Merge.wins`. Also an `OutboxRecord` (`seq: Int`, `payload: Data`) + `SwiftDataOutbox: Outbox` with `pending(limit:) -> [(seq, SyncOp)]` and `acknowledge(through seq:)` for Plan 4.

- [ ] **Step 1:** Add `{ try SwiftDataFamilyStore.make(inMemory: true) }` to `storeFactories`; add `outboxPreservesOrderAndAcks` test (append 3, pending → seq order, acknowledge(through: 2) → 1 left).
- [ ] **Step 2:** Run → new parameterised cases FAIL. **Step 3:** Implement. **Step 4:** `make core-test` → all PASS (both stores). **Step 5:** `make core-lint` clean. Commit `feat(core): SwiftData store + outbox`.

---

**Done when:** `make core-test` and `make core-lint` pass locally and in CI on a PR to `main`, and the PR is merged.

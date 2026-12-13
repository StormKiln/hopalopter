import Foundation
import MWPCore

public enum SyncEngineError: Error, Equatable, Sendable {
  /// This device already has credentials; pass `replacingExisting: true` (after the user
  /// confirms) to pair it again.
  case alreadyPaired
  /// The Keychain could not be read, so we cannot tell whether the device is paired.
  case credentialsUnavailable
  case pairingInProgress
}

extension SyncOp {
  /// The device that made this write.
  var deviceId: String {
    switch self {
    case .profile(let v): v.deviceId
    case .progress(let v): v.deviceId
    case .state(let v): v.deviceId
    case .listen(let v): v.deviceId
    case .favourite(let v): v.deviceId
    }
  }
}

/// A pending change the server keeps refusing (so nothing queued after it goes either).
/// Today only `device_mismatch` on an op carrying our own id: the token's device and our stored
/// device id disagree, so every op would fail. Skipping is no fix; renewing the connection is.
public struct StuckOp: Equatable, Sendable {
  /// Outbox `seq` of the op.
  public let seq: Int
  /// The server's error code (for example `device_mismatch`).
  public let code: String
}

/// Uploads the outbox and applies the family's changes (docs/sync-wire-contract.md, "Client
/// requirements"). Never more than one run in flight; triggers while running coalesce into one
/// follow-up run.
///
/// A run loops: take up to 100 pending ops (rewriting any whose `deviceId` is not ours first),
/// POST them with the stored cursor, acknowledge them, apply each change through
/// `FamilyStore.apply` (never re-queued), then save the new cursor, audio key and
/// `lastSyncedAt`. The cursor is saved only after the whole page is applied, so a run killed in
/// between re-applies the page next time, which is idempotent (LWW and listen ids). It goes on
/// while the server says `hasMore` or the outbox still has ops.
///
/// Ops of a type in `gatedOpTypes` are held back (left queued, not quarantined) until the server
/// has named the type in a `/sync` response, so a build that sends favourites can never have one
/// refused by a backend that predates them. What the server said is forgotten at the start of
/// every run (it may have been rolled back), so each run's first request goes without them and
/// they follow in the next request once the response names the type. If a backend refuses one
/// anyway, the engine asks again once before it quarantines the op.
@MainActor @Observable public final class SyncEngine {
  public static let uploadBatch = 100
  public static let maxAttempts = 5
  /// Op types an older backend refuses with `invalid_op`, which fails the whole batch. They are
  /// not uploaded (they stay queued) until a `/sync` response lists them in `opTypes`.
  static let gatedOpTypes: Set<String> = ["favourite"]

  public private(set) var status: SyncStatus
  /// Undecodable changes skipped since launch (diagnostics only).
  public private(set) var skippedChanges = 0
  /// Set when the last run stopped on an op the server refuses for a reason retrying can't fix
  /// (head of line: nothing after it is sent). The app offers to reconnect (`disconnect`, then
  /// `pair`). Cleared by a successful run, `pair` and `disconnect`.
  public private(set) var stuckOp: StuckOp?

  /// Called after a run that applied at least one change made by another device.
  @ObservationIgnored public var onRemoteChanges: (@MainActor () async -> Void)?
  /// Called when every run asked for so far is over, whatever the outcome (also on a device that
  /// is not paired, where it ends at once), after `onAudioKeyChanged` and `onRemoteChanges`. The
  /// first call is the moment the store holds whatever the family had to say, as far as it can.
  @ObservationIgnored public var onRunFinished: (@MainActor () -> Void)?
  /// Called by `pair` once the device is paired, just before the sync that drains the family's
  /// history is requested: every run that was going has been cancelled and has finished (its
  /// `onRunFinished` came before this), and the next `onRunFinished` is that drain's.
  @ObservationIgnored public var onPairingDrainStarting: (@MainActor () -> Void)?
  /// Called when `/sync` returns an audio key different from the stored one (already saved).
  @ObservationIgnored public var onAudioKeyChanged: (@MainActor (ContentEndpoint) -> Void)?
  /// Called during `pair` with the server-issued device id, before the first sync. The app
  /// switches its `DeviceIdProvider` here so new writes carry the new id.
  @ObservationIgnored public var onPaired: (@MainActor (String) -> Void)?
  /// Called by `pair` when joining a different family has cleared the old family's listeners,
  /// places, hearts, listens and queued changes, before the new credentials are saved and before
  /// `onPaired`. The app clears what it keeps beside them (`FamilyLocalState`, the selection, kid
  /// mode) and empties the screens' models, so nothing of the old family can be picked or written
  /// into the new one. Awaited.
  @ObservationIgnored public var onFamilyDataCleared: (@MainActor () async -> Void)?

  @ObservationIgnored private let api: SyncAPI
  @ObservationIgnored private let credentials: any SyncCredentialsStoring
  @ObservationIgnored private let outbox: any SyncOutbox
  @ObservationIgnored private let store: any FamilyStore
  @ObservationIgnored private let owner: any FamilyOwnerStoring
  @ObservationIgnored private let clock: any WallClock
  @ObservationIgnored private let sleeper: @Sendable (Duration) async throws -> Void
  @ObservationIgnored private let jitter: @Sendable () -> Double

  @ObservationIgnored private var runTask: Task<Void, Never>?
  @ObservationIgnored private var rerunRequested = false
  @ObservationIgnored private var manualRequested = false
  @ObservationIgnored private var isPairing = false
  /// Bumped by `pair` and `disconnect`; a run started under an older generation never saves.
  @ObservationIgnored private var generation = 0
  /// The token the server last answered 401 for: background triggers skip it, manual syncs retry.
  @ObservationIgnored private var revokedToken: String?
  /// Callbacks owed to the app, delivered by `drive()` once `runTask` is cleared.
  @ObservationIgnored private var pendingRemoteChanges = false
  @ObservationIgnored private var pendingEndpoint: ContentEndpoint?
  /// `opTypes` of the last `/sync` response (nil: not heard yet, or an older backend that does
  /// not say). Never saved and forgotten at the start of every run (`exchange`), so a backend
  /// that was rolled back is never trusted on what it said earlier.
  @ObservationIgnored private var serverOpTypes: Set<String>?

  public init(
    api: SyncAPI, credentials: any SyncCredentialsStoring, outbox: any SyncOutbox,
    store: any FamilyStore, owner: any FamilyOwnerStoring = MemoryFamilyOwner(),
    clock: any WallClock,
    sleeper: @escaping @Sendable (Duration) async throws -> Void = {
      try await Task.sleep(for: $0)
    },
    jitter: @escaping @Sendable () -> Double = { .random(in: 0...1) }
  ) {
    self.api = api
    self.credentials = credentials
    self.outbox = outbox
    self.store = store
    self.owner = owner
    self.clock = clock
    self.sleeper = sleeper
    self.jitter = jitter
    switch credentials.load() {
    case .paired(let c):
      status = .idle(lastSyncedAt: c.lastSyncedAt)
      // A device paired before the owner was recorded: say whose its data is.
      if owner.load() != c.familyId { owner.save(c.familyId) }
    case .notPaired: status = .notConnected
    case .unavailable: status = .unknown
    }
  }

  // MARK: Triggers

  /// Starts a run, or (while one is running) asks for exactly one follow-up run.
  public func requestSync(reason: SyncReason) {
    if reason == .manual { manualRequested = true }
    guard !isPairing else { return }  // `pair` syncs when it is done
    if runTask != nil {
      rerunRequested = true
      return
    }
    runTask = Task { [weak self] in await self?.drive() }
  }

  /// Requests a manual run and waits for it (and any follow-ups) to finish.
  public func syncNow() async {
    requestSync(reason: .manual)
    await waitForCurrentRun()
  }

  func waitForCurrentRun() async {
    await runTask?.value
  }

  /// Runs until no follow-up is requested, then clears `runTask` and only then calls
  /// `onAudioKeyChanged` / `onRemoteChanges`, so those callbacks may call `requestSync` or
  /// `syncNow` (which starts a fresh run instead of waiting on this one).
  private func drive() async {
    repeat {
      rerunRequested = false
      let manual = manualRequested
      manualRequested = false
      await runOnce(manual: manual)
    } while rerunRequested && !Task.isCancelled
    runTask = nil
    let endpoint = pendingEndpoint
    let remote = pendingRemoteChanges
    pendingEndpoint = nil
    pendingRemoteChanges = false
    if let endpoint { onAudioKeyChanged?(endpoint) }
    // The store changed even if a run then failed or was cancelled: let the app refresh.
    if remote, let onRemoteChanges { await onRemoteChanges() }
    onRunFinished?()
  }

  // MARK: Pairing

  /// Pairs this device. The caller guarantees quiescence: playback unloaded and no profile edit
  /// in flight.
  ///
  /// Order, chosen so no local write can be lost:
  /// 1. `redeem` (consumes the code).
  /// 1b. If the family just redeemed is not the one this device's data belonged to when pairing
  ///    began (`LocalFamily`, read before redeem), clear that data: rewind the old credentials'
  ///    cursor to the start (so a clear that stops half way, or a failed save in step 2, heals by
  ///    reading the old family's history again), empty the queue (so nothing of the old family
  ///    can reach the new one's server), then the store, then what the app keeps beside them
  ///    (`onFamilyDataCleared`). Runs were cancelled above and `isPairing` holds new ones back,
  ///    so nothing is sent in between. The same family keeps everything. When the Keychain
  ///    cannot be read nothing is ever cleared: a device whose data is not known to be another
  ///    family's is refused with `credentialsUnavailable` (before redeem when there is no record at
  ///    all; after it, with the code spent, when the record names another family).
  /// 2. Save the credentials. If this fails, the outbox is untouched (still the local id) and
  ///    the error is thrown; the user needs a new code.
  /// 3. Rewrite the outbox to the server `deviceId`. A failure here is not thrown: every run
  ///    checks each batch before upload and rewrites any op whose `deviceId` is not ours, so
  ///    nothing is uploaded with the old id (which the server would reject and we would
  ///    quarantine). The same check covers ops appended between these steps.
  /// 4. `onPaired(deviceId)`, so new writes use the server id.
  /// 5. `requestSync(.paired)` and return: the first drain (possibly many pages of the family's
  ///    history) runs in the background, so the app is usable while it streams in.
  ///
  /// If redeem or the save fails, the status is restored from the stored credentials and (if
  /// still paired) a sync is requested, since a run in flight was cancelled.
  public func pair(_ link: PairingLink, deviceName: String, replacingExisting: Bool = false)
    async throws
  {
    guard !isPairing else { throw SyncEngineError.pairingInProgress }
    switch credentials.load() {
    case .paired where !replacingExisting: throw SyncEngineError.alreadyPaired
    case .unavailable where !replacingExisting: throw SyncEngineError.credentialsUnavailable
    default: break
    }
    isPairing = true
    defer { isPairing = false }
    generation += 1
    runTask?.cancel()
    await runTask?.value

    let creds: SyncCredentials
    do {
      // Read before redeem: what this device's data belongs to must not depend on a second read
      // of a Keychain that may fail in between.
      let before = credentials.load()
      let local = localFamily(before)
      if local == .unreadable(nil) { throw SyncEngineError.credentialsUnavailable }
      creds = try await api.redeem(link, deviceName: deviceName)
      try await clearLocalFamilyIfDifferent(from: local, old: before, joining: creds.familyId)
      try credentials.save(creds)
    } catch {
      // We may have cancelled a run: put the status back and sync the old credentials again.
      isPairing = false
      switch credentials.load() {
      case .paired(let c):
        status = c.token == revokedToken ? .disconnected : .idle(lastSyncedAt: c.lastSyncedAt)
        requestSync(reason: .paired)
      case .notPaired: status = .notConnected
      case .unavailable: status = .unknown
      }
      throw error
    }
    revokedToken = nil
    stuckOp = nil
    serverOpTypes = nil
    status = .idle(lastSyncedAt: nil)
    owner.save(creds.familyId)
    _ = try? await outbox.rewriteDeviceId(to: creds.deviceId)
    onPaired?(creds.deviceId)
    isPairing = false
    onPairingDrainStarting?()
    requestSync(reason: .paired)
  }

  /// What this device's data belongs to, read when pairing begins: the family it is paired with
  /// (recorded as the owner too), else the one it last was, else nothing (never paired), else
  /// unreadable when the Keychain cannot be read.
  private func localFamily(_ before: SyncCredentialsLoad) -> LocalFamily {
    switch before {
    case .paired(let c):
      if owner.load() != c.familyId { owner.save(c.familyId) }
      return .family(c.familyId)
    case .notPaired: return owner.load().map(LocalFamily.family) ?? .none
    case .unavailable: return .unreadable(owner: owner.load())
    }
  }

  /// Step 1b of `pair`.
  private func clearLocalFamilyIfDifferent(
    from local: LocalFamily, old before: SyncCredentialsLoad, joining familyId: String
  ) async throws {
    switch local.decision(forJoining: familyId) {
    case .keep: return
    case .refuse: throw SyncEngineError.credentialsUnavailable
    case .clear: break
    }
    // The credentials read when pairing began, not read again: a second read that fails must not
    // skip the rewind that lets a failed clear heal.
    if case .paired(var old) = before, old.cursor != 0 {
      old.cursor = 0
      try credentials.save(old)
    }
    try await outbox.removeAll()
    try await store.removeAll()
    await onFamilyDataCleared?()
  }

  /// Forgets the credentials. Local profiles, places and listens stay (still the old family's:
  /// joining another one clears them first); pending ops stay in the outbox and are rewritten to
  /// the new device id if this device is paired again.
  public func disconnect() {
    generation += 1
    runTask?.cancel()
    if case .paired(let c) = credentials.load() { owner.save(c.familyId) }
    credentials.clear()
    serverOpTypes = nil
    revokedToken = nil
    stuckOp = nil
    status = .notConnected
  }

  // MARK: Run

  private enum RunError: Error {
    case exhausted(offline: Bool)
    case rewriteFailed
    case stuck(StuckOp)
  }

  private func runOnce(manual: Bool) async {
    let start: SyncCredentials
    switch credentials.load() {
    case .notPaired:
      status = .notConnected
      return
    case .unavailable:
      // Never treat an unreadable Keychain as "not paired".
      if manual { status = .error(SyncStatus.lockedText) }
      return
    case .paired(let c):
      start = c
    }
    if start.token == revokedToken && !manual {
      status = .disconnected
      return
    }
    let gen = generation
    status = .syncing
    var outcome: SyncStatus?
    do {
      let final = try await exchange(start, generation: gen)
      revokedToken = nil
      if generation == gen { stuckOp = nil }
      outcome = .idle(lastSyncedAt: final.lastSyncedAt)
    } catch RunError.stuck(let op) {
      if generation == gen { stuckOp = op }
      outcome = .error(SyncStatus.stuckText)
    } catch is CancellationError {
      outcome = nil
    } catch SyncAPIError.unauthorized {
      revokedToken = start.token
      outcome = .disconnected
    } catch RunError.exhausted(let offline) {
      outcome = offline ? .offline : .error(SyncStatus.unreachableText)
    } catch {
      outcome = .error(SyncStatus.failedText)
    }
    guard generation == gen else { return }  // disconnected or re-paired meanwhile
    if let outcome {
      status = outcome
    } else if case .paired(let c) = credentials.load() {
      status = .idle(lastSyncedAt: c.lastSyncedAt)
    }
  }

  private func exchange(_ start: SyncCredentials, generation gen: Int) async throws
    -> SyncCredentials
  {
    var c = start
    var needFeed = true  // the first request always reads the feed
    var failures = 0
    var reprobed = false  // a gated op was refused once: ask the backend again before blaming it
    serverOpTypes = nil
    while true {
      try Task.checkCancellation()
      let held = Self.gatedOpTypes.subtracting(serverOpTypes ?? [])
      var batch = try await outbox.pending(limit: Self.uploadBatch, holding: held)
      // Two passes: an op appended (with the old id) between a rewrite and the re-read gets
      // the second one. Never upload a foreign id: the server would reject it for good.
      for _ in 0..<2 where batch.contains(where: { $0.op.deviceId != c.deviceId }) {
        _ = try await outbox.rewriteDeviceId(to: c.deviceId)
        batch = try await outbox.pending(limit: Self.uploadBatch, holding: held)
      }
      guard batch.allSatisfy({ $0.op.deviceId == c.deviceId }) else {
        throw RunError.rewriteFailed
      }
      if batch.isEmpty && !needFeed { return c }

      let response: SyncResponse
      do {
        response = try await api.sync(c, ops: batch.map(\.op), cursor: c.cursor)
      } catch SyncAPIError.rejectedOp(let index, let code) {
        // That op can never succeed; resend the rest without backoff.
        guard batch.indices.contains(index) else { throw SyncAPIError.badResponse("bad_index") }
        // A mismatch on an op that already carries our id means the server and our credentials
        // disagree, not that the op is bad: don't throw local data away.
        // It stays at the head of the queue: report it so a grown-up can reconnect the device.
        if code == "device_mismatch" && batch[index].op.deviceId == c.deviceId {
          throw RunError.stuck(StuckOp(seq: batch[index].seq, code: code))
        }
        // A gated op may have been refused because the backend lost the type (rolled back since
        // it last said): forget what it said and hold the op until a response names the type
        // again. Only if it still names the type and refuses the op again is the op at fault.
        if Self.gatedOpTypes.contains(batch[index].op.wireType), !reprobed {
          reprobed = true
          serverOpTypes = nil
          needFeed = true
          continue
        }
        try await outbox.quarantine(seq: batch[index].seq)
        continue
      } catch let e as SyncAPIError where e.isRetryable {
        failures += 1
        guard failures < Self.maxAttempts else {
          throw RunError.exhausted(offline: e == .retryable("offline"))
        }
        try await sleeper(Self.backoff(attempt: failures - 1, jitter: jitter()))
        continue
      }
      failures = 0

      // The server has these ops now, whatever happens next.
      if let last = batch.last { try await outbox.acknowledge(through: last.seq, holding: held) }
      serverOpTypes = response.opTypes
      guard response.cursor >= c.cursor, !response.hasMore || response.cursor > c.cursor else {
        throw SyncAPIError.badResponse("cursor")
      }
      for raw in response.changes {
        guard let op = try? SyncOp.decoder.decode(SyncOp.self, from: raw) else {
          skippedChanges += 1
          continue
        }
        try await store.apply(op)
        if op.deviceId != c.deviceId { pendingRemoteChanges = true }
      }

      guard generation == gen else { throw CancellationError() }
      var next = c
      next.cursor = response.cursor
      next.audioKey = response.audioKey
      next.lastSyncedAt = clock.now()
      try credentials.save(next)
      let keyChanged = next.audioKey != c.audioKey
      c = next
      if keyChanged {
        pendingEndpoint = ContentEndpoint(cdnBase: c.cdnBase, audioKey: c.audioKey)
      }
      needFeed = response.hasMore
    }
  }

  /// `min(60, 2^attempt)` seconds scaled by `0.5 + jitter/2` (jitter in 0...1).
  static func backoff(attempt: Int, jitter: Double) -> Duration {
    let base = min(60, pow(2, Double(min(max(attempt, 0), 30))))
    let j = min(max(jitter, 0), 1)
    return .seconds(base * (0.5 + j / 2))
  }
}

extension SyncAPIError {
  var isRetryable: Bool {
    switch self {
    case .retryable, .rateLimited: true
    default: false
    }
  }
}

import Foundation
import SwiftData

/// An `Outbox` that can also be drained by the sync engine.
public protocol SyncOutbox: Outbox {
  /// Up to `limit` queued, non-quarantined ops in `seq` order, skipping those whose
  /// `SyncOp.wireType` is in `holding` (they stay queued, untouched, and do not count towards
  /// `limit`). The engine holds back an op type the server has not said it accepts.
  func pending(limit: Int, holding: Set<String>) async throws -> [(seq: Int, op: SyncOp)]
  /// Removes the non-quarantined rows up to `seq`, except those whose type is in `holding`.
  func acknowledge(through seq: Int, holding: Set<String>) async throws
  /// Marks one row quarantined: excluded from `pending`, never removed by `acknowledge`, counted
  /// by `quarantinedCount`. Unknown or already-quarantined `seq` is a no-op.
  func quarantine(seq: Int) async throws
  func quarantinedCount() async throws -> Int
  /// Rewrites `deviceId` in every non-quarantined row (undecodable rows get quarantined, as in
  /// `pending`). Keeps `seq` order and listen ids. Returns the number of rows rewritten.
  func rewriteDeviceId(to newId: String) async throws -> Int
  /// Deletes every row, quarantined ones too: what was queued for one family must never reach
  /// another. `seq` is not reset, so an acknowledge still in flight for the old rows can never
  /// remove a row queued afterwards.
  func removeAll() async throws
}

extension SyncOutbox {
  public func pending(limit: Int) async throws -> [(seq: Int, op: SyncOp)] {
    try await pending(limit: limit, holding: [])
  }

  public func acknowledge(through seq: Int) async throws {
    try await acknowledge(through: seq, holding: [])
  }
}

extension SyncOp {
  /// Ops with the same key replace each other under last-writer-wins, so a pending op may be
  /// dropped once a newer one with the same key is queued. Listens are never compacted (nil).
  var compactionKey: String? {
    switch self {
    case .profile(let v): "profile\u{1F}\(v.id)"
    case .progress(let v): "progress\u{1F}\(v.profileId)\u{1F}\(v.episodeId)"
    case .state(let v): "state\u{1F}\(v.profileId)"
    case .favourite(let v): "favourite\u{1F}\(v.profileId)\u{1F}\(v.episodeId)"
    case .listen: nil
    }
  }

  /// `updatedAt` and `deviceId`, for `Merge.wins` (nil for listens).
  var lwwStamp: (Date, String)? {
    switch self {
    case .profile(let v): (v.updatedAt, v.deviceId)
    case .progress(let v): (v.updatedAt, v.deviceId)
    case .state(let v): (v.updatedAt, v.deviceId)
    case .favourite(let v): (v.updatedAt, v.deviceId)
    case .listen: nil
    }
  }

  /// True when `self`, queued after `older` (same key), makes `older` pointless to send.
  func supersedes(_ older: SyncOp) -> Bool {
    guard let key = compactionKey, key == older.compactionKey, let mine = lwwStamp,
      let theirs = older.lwwStamp
    else { return false }
    return Merge.wins(mine, over: theirs)
  }

  /// Copy with `deviceId` replaced; every other field (including listen ids) unchanged.
  func withDeviceId(_ newId: String) -> SyncOp {
    switch self {
    case .profile(var v):
      v.deviceId = newId
      return .profile(v)
    case .progress(var v):
      v.deviceId = newId
      return .progress(v)
    case .state(var v):
      v.deviceId = newId
      return .state(v)
    case .listen(var v):
      v.deviceId = newId
      return .listen(v)
    case .favourite(var v):
      v.deviceId = newId
      return .favourite(v)
    }
  }
}

/// Persistent queue of `SyncOp`s awaiting upload. `seq` comes from a never-deleted counter row,
/// starting at 1, so it is strictly increasing across drains and relaunches.
///
/// Compaction: appending a profile, progress, state or favourite op deletes the pending
/// (non-quarantined) ops with the same key that it wins over (`Merge.wins`), then inserts it with
/// a new `seq`.
/// Rows are never changed in place, so an in-flight batch's `acknowledge(through:)` can never
/// delete a newer op. Listens are never compacted.
///
/// One outbox actor per `ModelContainer`: the counter row is read-modify-written per actor.
@ModelActor public actor SwiftDataOutbox: SyncOutbox {
  public static func make(inMemory: Bool) throws -> SwiftDataOutbox {
    SwiftDataOutbox(modelContainer: try SwiftDataStack.makeContainer(inMemory: inMemory))
  }

  public func append(_ op: SyncOp) async throws {
    try await append(contentsOf: [op])
  }

  /// One transaction for the whole batch: each op compacts and takes the next `seq` as a single
  /// append would, then everything is saved at once.
  public func append(contentsOf ops: [SyncOp]) async throws {
    guard !ops.isEmpty else { return }
    let counter: OutboxCounterRecord
    if let c = try modelContext.fetch(FetchDescriptor<OutboxCounterRecord>()).first {
      counter = c
    } else {
      counter = OutboxCounterRecord()
      modelContext.insert(counter)
    }
    do {
      for op in ops { try queue(op, counter: counter) }
      try modelContext.save()
    } catch {
      // Nothing of a failed batch stays pending in the context (seq counter included), to be
      // saved by a later, unrelated write.
      modelContext.rollback()
      throw error
    }
  }

  /// Counts this outbox's saves from now on (tests pin one save per batch).
  func countSaves() -> SaveCounter { SaveCounter(context: modelContext) }

  private func queue(_ op: SyncOp, counter: OutboxCounterRecord) throws {
    let payload = try SyncOp.encoder.encode(op)
    let seq = counter.nextSeq
    counter.nextSeq = seq + 1
    let key = op.compactionKey
    if let key {
      let same = try modelContext.fetch(
        FetchDescriptor<OutboxRecord>(
          predicate: #Predicate { $0.compactionKey == key && !$0.quarantined }))
      for row in same {
        // Undecodable rows are left for `pending` to quarantine.
        if let old = try? SyncOp.decoder.decode(SyncOp.self, from: row.payload),
          op.supersedes(old)
        {
          modelContext.delete(row)
        }
      }
    }
    modelContext.insert(OutboxRecord(seq: seq, payload: payload, compactionKey: key))
  }

  public func pending(limit: Int, holding: Set<String>) async throws -> [(
    seq: Int, op: SyncOp
  )] {
    guard limit > 0 else { return [] }
    var out: [(seq: Int, op: SyncOp)] = []
    var changed = false
    var after = Int.min
    // Pages of at most the rows still wanted; another page only when some were undecodable
    // or held back.
    while out.count < limit {
      let floor = after
      var page = FetchDescriptor<OutboxRecord>(
        predicate: #Predicate { !$0.quarantined && $0.seq > floor },
        sortBy: [SortDescriptor(\.seq)])
      page.fetchLimit = limit - out.count
      let rows = try modelContext.fetch(page)
      for row in rows {
        after = row.seq
        if let op = try? SyncOp.decoder.decode(SyncOp.self, from: row.payload) {
          if !holding.contains(op.wireType) { out.append((seq: row.seq, op: op)) }
        } else {
          row.quarantined = true
          changed = true
        }
      }
      if rows.count < page.fetchLimit ?? 0 { break }  // no more rows
    }
    if changed { try modelContext.save() }
    return out
  }

  public func acknowledge(through seq: Int, holding: Set<String>) async throws {
    if holding.isEmpty {
      try modelContext.delete(
        model: OutboxRecord.self, where: #Predicate { $0.seq <= seq && !$0.quarantined })
    } else {
      let rows = try modelContext.fetch(
        FetchDescriptor<OutboxRecord>(predicate: #Predicate { $0.seq <= seq && !$0.quarantined }))
      for row in rows {
        // An undecodable row is not held: it goes, as it does without `holding`.
        if let op = try? SyncOp.decoder.decode(SyncOp.self, from: row.payload),
          holding.contains(op.wireType)
        {
          continue
        }
        modelContext.delete(row)
      }
    }
    try modelContext.save()
  }

  /// Rows whose payload could not be decoded; kept (not deleted) but excluded from `pending`.
  public func quarantinedCount() async throws -> Int {
    try modelContext.fetchCount(
      FetchDescriptor<OutboxRecord>(predicate: #Predicate { $0.quarantined }))
  }

  public func quarantine(seq: Int) async throws {
    let rows = try modelContext.fetch(
      FetchDescriptor<OutboxRecord>(predicate: #Predicate { $0.seq == seq && !$0.quarantined }))
    guard !rows.isEmpty else { return }
    for row in rows { row.quarantined = true }
    try modelContext.save()
  }

  public func rewriteDeviceId(to newId: String) async throws -> Int {
    let rows = try modelContext.fetch(
      FetchDescriptor<OutboxRecord>(
        predicate: #Predicate { !$0.quarantined }, sortBy: [SortDescriptor(\.seq)]))
    var rewritten = 0
    var changed = false
    for row in rows {
      guard let op = try? SyncOp.decoder.decode(SyncOp.self, from: row.payload) else {
        row.quarantined = true
        changed = true
        continue
      }
      row.payload = try SyncOp.encoder.encode(op.withDeviceId(newId))
      rewritten += 1
      changed = true
    }
    if changed { try modelContext.save() }
    return rewritten
  }

  public func removeAll() async throws {
    do {
      try modelContext.delete(model: OutboxRecord.self)
      try modelContext.save()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}

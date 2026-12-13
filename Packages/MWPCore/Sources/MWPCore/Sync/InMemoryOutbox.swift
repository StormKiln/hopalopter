import Foundation

/// Non-persistent `SyncOutbox` for tests and previews. Same `seq` and compaction semantics as
/// `SwiftDataOutbox`: starts at 1, strictly increasing, never reset by `acknowledge`.
public actor InMemoryOutbox: SyncOutbox {
  private var rows: [(seq: Int, op: SyncOp, quarantined: Bool)] = []
  private var nextSeq = 1

  public init() {}

  /// Compacts like `SwiftDataOutbox.append`: drops pending ops with the same key that `op` wins
  /// over, then queues `op` with a new `seq` (never changes a row in place).
  public func append(_ op: SyncOp) async throws {
    rows.removeAll { !$0.quarantined && op.supersedes($0.op) }
    rows.append((seq: nextSeq, op: op, quarantined: false))
    nextSeq += 1
  }

  public func pending(limit: Int, holding: Set<String>) async throws -> [(seq: Int, op: SyncOp)] {
    guard limit > 0 else { return [] }
    return rows.lazy.filter { !$0.quarantined && !holding.contains($0.op.wireType) }
      .prefix(limit).map { (seq: $0.seq, op: $0.op) }
  }

  public func acknowledge(through seq: Int, holding: Set<String>) async throws {
    rows.removeAll { $0.seq <= seq && !$0.quarantined && !holding.contains($0.op.wireType) }
  }

  public func quarantine(seq: Int) async throws {
    guard let i = rows.firstIndex(where: { $0.seq == seq }) else { return }
    rows[i].quarantined = true
  }

  public func quarantinedCount() async throws -> Int {
    rows.count { $0.quarantined }
  }

  public func rewriteDeviceId(to newId: String) async throws -> Int {
    var n = 0
    for i in rows.indices where !rows[i].quarantined {
      rows[i].op = rows[i].op.withDeviceId(newId)
      n += 1
    }
    return n
  }

  public func removeAll() async throws { rows = [] }
}

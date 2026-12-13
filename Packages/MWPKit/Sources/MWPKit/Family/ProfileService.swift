import Foundation
import MWPCore
import Observation

public enum ProfileValidationError: Error, Equatable {
  case nameEmpty, nameTooLong, nameInvalidCharacters, symbolTooLong, badColor
}

/// Creates, edits and soft-deletes profiles. Every write goes to the store and is mirrored
/// as a `SyncOp.profile` in the outbox. Writes are serialised, and `updatedAt` is strictly
/// greater than this service's previous stamp and the stored profile's stamp, so
/// last-writer-wins never ties or loses to a skewed older clock.
///
/// The store write and the outbox append are not atomic: a failure between them leaves the
/// store written without its op (Plan 4 follow-up: reconcile by re-enqueueing).
@MainActor @Observable
public final class ProfileService {
  public private(set) var profiles: [Profile] = []

  private let store: any FamilyStore
  private let outbox: any Outbox
  private let deviceId: @MainActor () -> String
  private let clock: any WallClock
  private var lastStampMs: Int64?
  private var tail: Task<Void, Never>?

  /// `deviceId` is read for every write, so a device that pairs stamps later writes with the
  /// server-issued id.
  public init(
    store: any FamilyStore, outbox: any Outbox, deviceId: @escaping @MainActor () -> String,
    clock: any WallClock
  ) {
    self.store = store
    self.outbox = outbox
    self.deviceId = deviceId
    self.clock = clock
  }

  /// A fixed device id (tests, previews).
  public convenience init(
    store: any FamilyStore, outbox: any Outbox, deviceId: String, clock: any WallClock
  ) {
    self.init(store: store, outbox: outbox, deviceId: { deviceId }, clock: clock)
  }

  /// Drops the list held in memory without reading the store: this device left the family the
  /// profiles belonged to.
  public func forgetAll() { profiles = [] }

  public func refresh() async throws {
    profiles = Self.sorted(try await store.profiles())
  }

  /// A new listener is a kid unless `kind` says otherwise (a family story app).
  @discardableResult
  public func create(
    name: String, symbol: String, colorHex: String, kind: ListenerKind = .kid
  ) async throws -> Profile {
    try await serialised {
      let fields = try Self.validate(name: name, symbol: symbol, colorHex: colorHex)
      let existing = try await self.store.profiles()
      let profile = Profile(
        id: UUID().uuidString.lowercased(), name: fields.name,
        avatar: Avatar(symbol: fields.symbol, colorHex: fields.colorHex),
        sortOrder: (existing.map(\.sortOrder).max() ?? -1) + 1,
        updatedAt: self.nextStamp(after: nil), deviceId: self.deviceId(), deleted: false,
        kind: kind)
      try await self.write(profile)
      return profile
    }
  }

  /// Validates only the fields that changed, so profiles that arrived from sync with
  /// values this app would not create (e.g. `#RRGGBBAA`) can still be edited.
  public func update(_ p: Profile) async throws {
    try await serialised {
      let old = try await self.store.profiles().first { $0.id == p.id }
      var next = p
      if old == nil || old?.name != p.name {
        next.name = try Self.validName(p.name)
      }
      if old == nil || old?.avatar.symbol != p.avatar.symbol {
        try Self.validSymbol(p.avatar.symbol)
      }
      if old == nil || old?.avatar.colorHex != p.avatar.colorHex {
        next.avatar.colorHex = try Self.validColor(p.avatar.colorHex)
      }
      next.updatedAt = self.nextStamp(after: old?.updatedAt ?? p.updatedAt)
      next.deviceId = self.deviceId()
      try await self.write(next)
    }
  }

  /// Soft delete: the profile stays in the store as a tombstone so the deletion syncs.
  /// Unknown ids are ignored.
  public func delete(id: String) async throws {
    try await serialised {
      guard var p = try await self.store.profiles().first(where: { $0.id == id }) else { return }
      p.deleted = true
      p.updatedAt = self.nextStamp(after: p.updatedAt)
      p.deviceId = self.deviceId()
      try await self.write(p)
    }
  }

  /// Runs `op` after every previously submitted write has finished.
  private func serialised<T: Sendable>(
    _ op: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let previous = tail
    let task = Task { @MainActor () async throws -> T in
      await previous?.value
      return try await op()
    }
    tail = Task { _ = try? await task.value }
    return try await task.value
  }

  private func write(_ p: Profile) async throws {
    try await store.upsert(p)
    try await outbox.append(.profile(p))
    try await refresh()
  }

  private func nextStamp(after floor: Date?) -> Date {
    var ms = epochMillis(clock.now())
    if let last = lastStampMs { ms = max(ms, last + 1) }
    if let floor { ms = max(ms, epochMillis(floor) + 1) }
    lastStampMs = ms
    return Date(timeIntervalSince1970: Double(ms) / 1000)
  }

  private static func sorted(_ ps: [Profile]) -> [Profile] {
    ps.sorted { ($0.sortOrder, $0.id) < ($1.sortOrder, $1.id) }
  }

  static func validate(name: String, symbol: String, colorHex: String) throws -> (
    name: String, symbol: String, colorHex: String
  ) {
    let n = try validName(name)
    try validSymbol(symbol)
    return (n, symbol, try validColor(colorHex))
  }

  /// Returns the trimmed name.
  static func validName(_ name: String) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let count = trimmed.unicodeScalars.count
    if count == 0 { throw ProfileValidationError.nameEmpty }
    if count > 60 { throw ProfileValidationError.nameTooLong }
    for s in trimmed.unicodeScalars where isForbidden(s) {
      throw ProfileValidationError.nameInvalidCharacters
    }
    return trimmed
  }

  static func validSymbol(_ symbol: String) throws {
    let count = symbol.unicodeScalars.count
    if count == 0 || count > 64 { throw ProfileValidationError.symbolTooLong }
  }

  /// Returns the colour normalised to uppercase `#RRGGBB`.
  static func validColor(_ colorHex: String) throws -> String {
    guard isHexColor(colorHex) else { throw ProfileValidationError.badColor }
    return colorHex.uppercased()
  }

  /// Mirrors the backend device-name rule: no Cc/Cf (except ZWJ and VS16), Cs, Co, Cn, Zl, Zp.
  private static func isForbidden(_ s: Unicode.Scalar) -> Bool {
    if s.value == 0x200D || s.value == 0xFE0F { return false }
    switch s.properties.generalCategory {
    case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator,
      .paragraphSeparator:
      return true
    default:
      return false
    }
  }

  private static func isHexColor(_ s: String) -> Bool {
    let u = Array(s.utf8)
    guard u.count == 7, u[0] == UInt8(ascii: "#") else { return false }
    return u.dropFirst().allSatisfy {
      ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
    }
  }
}

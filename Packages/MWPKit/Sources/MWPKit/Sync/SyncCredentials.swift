import Foundation

public struct SyncCredentials: Codable, Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public var apiBase: URL
  public var familyId: String
  public var deviceId: String
  public var token: String
  public var cdnBase: URL
  public var audioKey: String
  public var cursor: Int
  public var lastSyncedAt: Date?

  public init(
    apiBase: URL, familyId: String, deviceId: String, token: String, cdnBase: URL,
    audioKey: String, cursor: Int, lastSyncedAt: Date?
  ) {
    self.apiBase = apiBase
    self.familyId = familyId
    self.deviceId = deviceId
    self.token = token
    self.cdnBase = cdnBase
    self.audioKey = audioKey
    self.cursor = cursor
    self.lastSyncedAt = lastSyncedAt
  }

  /// Never prints the token or audio key.
  public var description: String {
    "SyncCredentials(familyId: \(familyId), deviceId: \(deviceId), cursor: \(cursor))"
  }
  public var debugDescription: String { description }
}

public enum SyncCredentialsLoad: Equatable, Sendable {
  case paired(SyncCredentials)
  case notPaired
  /// The Keychain could not be read or the stored item is unreadable. Do not treat the device
  /// as unpaired (that could lead to overwriting good credentials).
  case unavailable
}

public protocol SyncCredentialsStoring: Sendable {
  func load() -> SyncCredentialsLoad
  func save(_ credentials: SyncCredentials) throws
  func clear()
}

public enum SyncCredentialsStoreError: Error, Equatable { case writeFailed }

/// Stores the credentials as one JSON item in the Keychain (via the `KeyValueSecureStore` seam).
public struct KeychainSyncCredentialsStore: SyncCredentialsStoring {
  public static let account = "sync-credentials"
  public static let service = "mwp.sync"

  private let store: any KeyValueSecureStore

  public init(
    store: any KeyValueSecureStore = KeychainStore(service: KeychainSyncCredentialsStore.service)
  ) {
    self.store = store
  }

  public func load() -> SyncCredentialsLoad {
    switch store.read(account: Self.account) {
    case .notFound: return .notPaired
    case .failure: return .unavailable
    case .found(let json):
      guard let c = try? JSONDecoder().decode(SyncCredentials.self, from: Data(json.utf8)) else {
        return .unavailable
      }
      return .paired(c)
    }
  }

  public func save(_ credentials: SyncCredentials) throws {
    let data = try JSONEncoder().encode(credentials)
    guard let json = String(data: data, encoding: .utf8),
      store.write(json, account: Self.account)
    else { throw SyncCredentialsStoreError.writeFailed }
  }

  public func clear() { _ = store.delete(account: Self.account) }
}

import Foundation
import Security

/// Minimal secure key/value storage, so tests can avoid the real Keychain.
public enum SecureReadResult: Equatable, Sendable {
  case found(String)
  case notFound, failure
}

public protocol KeyValueSecureStore: Sendable {
  func read(account: String) -> SecureReadResult
  func write(_ value: String, account: String) -> Bool
  /// Removes the item. Returns true if it is gone (including when it never existed).
  func delete(account: String) -> Bool
}

/// `kSecClassGenericPassword` items scoped by `service`, readable after first unlock and
/// never migrated to another device.
public struct KeychainStore: KeyValueSecureStore {
  public let service: String

  public init(service: String) { self.service = service }

  private func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      // macOS: use the iOS-style keychain (no legacy file keychain / ACL prompts).
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  public func read(account: String) -> SecureReadResult {
    var q = query(account)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &out)
    if status == errSecItemNotFound { return .notFound }
    guard status == errSecSuccess, let data = out as? Data,
      let s = String(data: data, encoding: .utf8)
    else { return .failure }
    return .found(s)
  }

  public func write(_ value: String, account: String) -> Bool {
    let data = Data(value.utf8)
    let status = SecItemUpdate(
      query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecSuccess { return true }
    guard status == errSecItemNotFound else { return false }
    var add = query(account)
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }
}

extension KeychainStore {
  public func delete(account: String) -> Bool {
    let status = SecItemDelete(query(account) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }
}

public struct DeviceIdentity: Sendable {
  public static let account = "device-id"

  private final class Cache: @unchecked Sendable {
    struct Entry {
      var id: String
      var persisted: Bool
    }
    let lock = NSLock()
    var entries: [String: Entry] = [:]
  }
  private static let cache = Cache()

  /// The device id: a lowercase UUID generated once and kept in the Keychain.
  ///
  /// The id is memoised per process and service, so every call in one process returns the
  /// same value even if the Keychain misbehaves. If the Keychain read fails (anything other
  /// than "not found") or the write fails, a process-only id is used, the stored value is
  /// never overwritten after a read failure, and persisting is retried on later calls. Within
  /// one process the memoised id is kept even if a later read returns a different persisted
  /// id; the persisted one takes effect on the next launch.
  public static func current(keychainService: String = "mwp.device") -> String {
    current(service: keychainService, store: KeychainStore(service: keychainService))
  }

  public static func current(service: String, store: any KeyValueSecureStore) -> String {
    cache.lock.lock()
    defer { cache.lock.unlock() }
    if var entry = cache.entries[service] {
      if !entry.persisted {
        switch store.read(account: account) {
        case .found(let v) where isValid(v):
          entry.persisted = true
        case .notFound, .found:
          entry.persisted = store.write(entry.id, account: account)
        case .failure:
          break
        }
        cache.entries[service] = entry
      }
      return entry.id
    }
    var id = UUID().uuidString.lowercased()
    var persisted = false
    switch store.read(account: account) {
    case .found(let v) where isValid(v):
      id = v
      persisted = true
    case .notFound, .found:
      persisted = store.write(id, account: account)
    case .failure:
      break
    }
    cache.entries[service] = Cache.Entry(id: id, persisted: persisted)
    return id
  }

  private static func isValid(_ s: String) -> Bool {
    UUID(uuidString: s) != nil && s == s.lowercased()
  }
}

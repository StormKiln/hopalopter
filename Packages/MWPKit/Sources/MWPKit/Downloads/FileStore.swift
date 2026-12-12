import CryptoKit
import Foundation
import MWPCore

/// Everything needed to verify and store a download, small enough to live in a URLSession task's
/// `taskDescription` so a download survives app relaunch without any in-memory bookkeeping.
public struct DownloadDescriptor: Codable, Sendable, Equatable {
  public var episodeId: String
  public var sha256: String
  public var ext: String
  public var size: Int64

  public init(episodeId: String, sha256: String, ext: String, size: Int64) {
    self.episodeId = episodeId
    self.sha256 = sha256
    self.ext = ext
    self.size = size
  }

  public init(_ episode: Episode) {
    self.init(
      episodeId: episode.id, sha256: episode.sha256.lowercased(), ext: episode.format.rawValue,
      size: episode.sizeBytes)
  }

  /// Ids are catalog slugs, sha256 is 64 lowercase hex, ext is a known audio extension. Anything
  /// else could escape the audio directory when used in a file name, so it is rejected.
  public var isValid: Bool {
    Self.isValidId(episodeId) && Self.isValidSha(sha256) && (ext == "m4a" || ext == "mp3")
  }

  static func isValidId(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    guard (1...128).contains(bytes.count), let first = bytes.first else { return false }
    func alnum(_ b: UInt8) -> Bool { (97...122).contains(b) || (48...57).contains(b) }
    return alnum(first) && bytes.dropFirst().allSatisfy { alnum($0) || $0 == 45 }
  }

  static func isValidSha(_ sha: String) -> Bool {
    sha.utf8.count == 64
      && sha.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  public var fileName: String { "\(episodeId)-\(sha256.prefix(12)).\(ext)" }

  var json: String {
    (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  static func decode(_ string: String?) -> DownloadDescriptor? {
    guard let string, let d = try? JSONDecoder().decode(Self.self, from: Data(string.utf8)),
      d.isValid
    else { return nil }
    return d
  }
}

public enum InstallResult: Sendable, Equatable {
  case installed
  case checksumMismatch
  case ioError(String)
}

/// A story that was asked for and has no verified file yet. Saved when it is queued and when it
/// fails, and dropped when it installs or is removed, so a relaunch can queue it again.
public struct PendingDownload: Codable, Sendable, Equatable {
  public var episodeId: String
  /// The catalog's sha256 when it was queued: a checksum failure is only worth retrying once
  /// the catalog's sha has changed.
  public var sha256: String
  /// Why the last attempt failed; nil while it is queued or running (an interrupted attempt).
  public var failure: String?
  /// It was queued by the automatic downloader, not asked for by the user: the automatic
  /// downloader owns it (queues it again when it is still wanted, takes it back when it is not),
  /// and the resumer leaves it alone.
  public var automatic: Bool

  /// A list saved before the sha was kept has none: "" differs from every catalog sha, so a
  /// checksum failure in it is tried once more.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    episodeId = try c.decode(String.self, forKey: .episodeId)
    sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
    failure = try c.decodeIfPresent(String.self, forKey: .failure)
    automatic = try c.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
  }

  public init(episodeId: String, sha256: String, failure: String?, automatic: Bool = false) {
    self.episodeId = episodeId
    self.sha256 = sha256
    self.failure = failure
    self.automatic = automatic
  }
}

/// On-disk audio cache: `<root>/<episodeId>-<sha256 prefix 12>.<ext>`, plus a manifest of files
/// that passed sha256 verification (so lookups never re-hash), and `pending.json`, the stories
/// still to fetch (`PendingDownload`).
public actor FileStore: LocalFileResolving {
  struct Entry: Codable, Equatable {
    var episodeId: String
    var sha256: String
    var size: Int64
  }

  public nonisolated let root: URL
  nonisolated var stagingDirectory: URL {
    root.appendingPathComponent("Staging", isDirectory: true)
  }
  private var manifestURL: URL { root.appendingPathComponent("manifest.json") }
  private static let pendingName = "pending.json"
  private var pendingURL: URL { root.appendingPathComponent(Self.pendingName) }
  private var manifest: [String: Entry]?
  private var pending: [PendingDownload]?

  public init(root: URL) {
    self.root = root
    Self.prepare(root)
    try? FileManager.default.createDirectory(
      at: root.appendingPathComponent("Staging", isDirectory: true),
      withIntermediateDirectories: true)
    // Staging is scratch space; clear it before any download callback can add to it.
    let staging = root.appendingPathComponent("Staging", isDirectory: true)
    for url
      in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil))
      ?? []
    {
      try? FileManager.default.removeItem(at: url)
    }
  }

  /// `Application Support/Audio` (namespaced by bundle id on macOS, where Application Support is
  /// shared between apps).
  public static func defaultRoot() -> URL {
    var base =
      (try? FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? FileManager.default.temporaryDirectory
    #if os(macOS)
      base.appendPathComponent(
        Bundle.main.bundleIdentifier ?? "MagicWoodsPlayer", isDirectory: true)
    #endif
    return base.appendingPathComponent("Audio", isDirectory: true)
  }

  private static func prepare(_ root: URL) {
    var attributes: [FileAttributeKey: Any] = [:]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    try? FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: attributes)
    var url = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }

  public nonisolated static func fileName(for episode: Episode) -> String {
    DownloadDescriptor(episode).fileName
  }

  /// A fresh path in the staging area. `episodeId` must be valid (callers validate first).
  nonisolated func stagingURL(for episodeId: String) -> URL {
    stagingDirectory.appendingPathComponent("\(episodeId)-\(UUID().uuidString).part")
  }

  /// `root/name`, only if the resolved path stays directly under root.
  private func safeURL(_ name: String) -> URL? {
    let rootPath = root.standardizedFileURL.path
    let url = root.appendingPathComponent(name).standardizedFileURL
    guard url.path.hasPrefix(rootPath + "/"), url.deletingLastPathComponent().path == rootPath
    else { return nil }
    return url
  }

  // MARK: Lookup

  public func localURL(for episode: Episode) -> URL? {
    let d = DownloadDescriptor(episode)
    guard d.isValid, let url = safeURL(d.fileName) else { return nil }
    var entries = loadManifest()
    guard let entry = entries[d.fileName], entry.sha256 == d.sha256 else { return nil }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    guard size == entry.size else {
      // Missing or truncated: forget it so it is fetched again.
      entries[d.fileName] = nil
      try? saveManifest(entries)
      return nil
    }
    return url
  }

  public func usage() -> Int64 {
    var entries = loadManifest()
    var total: Int64 = 0
    for (name, entry) in entries {
      if let url = safeURL(name), FileManager.default.fileExists(atPath: url.path) {
        total += entry.size
      } else {
        entries[name] = nil
      }
    }
    if entries.count != loadManifest().count { try? saveManifest(entries) }
    return total
  }

  public func remove(collectionId: String, index: CatalogIndex) {
    for season in index.seasons(inCollection: collectionId) {
      for episode in index.episodes(inSeason: season.id) { remove(episodeId: episode.id) }
    }
  }

  /// Deletes every stored file (any hash) for the episode, and forgets that it was wanted.
  public func remove(episodeId: String) {
    var entries = loadManifest()
    for (name, entry) in entries where entry.episodeId == episodeId {
      if let url = safeURL(name) { try? FileManager.default.removeItem(at: url) }
      entries[name] = nil
    }
    try? saveManifest(entries)
    clearPending([episodeId])
  }

  // MARK: Pending

  /// Stories still to fetch, in the order they were asked for.
  public func pendingDownloads() -> [PendingDownload] { loadPending() }

  /// Records that the stories are wanted (queued): new ones go last, and a story already there
  /// takes the new sha and forgets its old failure. `automatic` says who asked. The user always
  /// wins: asking for a story the automatic downloader queued takes it over, and an automatic
  /// request never takes a user's record over (it would then be taken back with the automatic
  /// ones). Callers pass valid descriptors only.
  public func markPending(_ wanted: [DownloadDescriptor], automatic: Bool = false) {
    var list = loadPending()
    for d in wanted {
      if let i = list.firstIndex(where: { $0.episodeId == d.episodeId }) {
        list[i].sha256 = d.sha256
        list[i].failure = nil
        list[i].automatic = list[i].automatic && automatic
      } else {
        list.append(
          PendingDownload(
            episodeId: d.episodeId, sha256: d.sha256, failure: nil, automatic: automatic))
      }
    }
    savePending(list)
  }

  /// Notes why a story failed. Never adds one: a story removed meanwhile must stay forgotten.
  public func recordFailure(episodeId: String, message: String) {
    var list = loadPending()
    guard let i = list.firstIndex(where: { $0.episodeId == episodeId }) else { return }
    list[i].failure = message
    savePending(list)
  }

  public func clearPending(_ ids: some Sequence<String>) {
    let drop = Set(ids)
    let list = loadPending()
    let kept = list.filter { !drop.contains($0.episodeId) }
    if kept.count != list.count { savePending(kept) }
  }

  private func loadPending() -> [PendingDownload] {
    if let pending { return pending }
    let loaded =
      (try? Data(contentsOf: pendingURL)).flatMap {
        try? JSONDecoder().decode([PendingDownload].self, from: $0)
      } ?? []
    pending = loaded
    return loaded
  }

  /// Best effort, like the other writes here: a failed write only loses the memory of what was
  /// wanted (the story is still fetched this session).
  private func savePending(_ list: [PendingDownload]) {
    pending = list
    guard let data = try? JSONEncoder().encode(list) else { return }
    try? data.write(to: pendingURL, options: .atomic)
  }

  // MARK: Install

  func install(staged: URL, for episode: Episode) -> InstallResult {
    install(staged: staged, descriptor: DownloadDescriptor(episode))
  }

  /// Verifies the staged file's sha256 (streamed); on success moves it into place, records it,
  /// then deletes older versions of the episode. The staged file is always consumed.
  func install(staged: URL, descriptor d: DownloadDescriptor) -> InstallResult {
    defer { try? FileManager.default.removeItem(at: staged) }
    guard d.isValid, let dest = safeURL(d.fileName) else { return .ioError("invalid") }
    _ = loadManifest()  // runs the first-use sweep before a new file lands in root
    let digest: String
    do { digest = try Self.sha256Hex(of: staged) } catch {
      return .ioError("unreadable download")
    }
    guard digest == d.sha256 else { return .checksumMismatch }
    let size =
      ((try? FileManager.default.attributesOfItem(atPath: staged.path))?[.size] as? Int64) ?? 0

    // A same-name file is set aside, not deleted, until the manifest is safely written.
    let aside = dest.appendingPathExtension("old")
    var displaced = false
    do {
      try? FileManager.default.removeItem(at: aside)
      if FileManager.default.fileExists(atPath: dest.path) {
        try FileManager.default.moveItem(at: dest, to: aside)
        displaced = true
      }
      try FileManager.default.moveItem(at: staged, to: dest)
    } catch {
      if displaced { try? FileManager.default.moveItem(at: aside, to: dest) }
      return .ioError("could not store file")
    }
    var entries = loadManifest()
    let stale = entries.filter { $0.value.episodeId == d.episodeId && $0.key != d.fileName }
    for name in stale.keys { entries[name] = nil }
    entries[d.fileName] = Entry(episodeId: d.episodeId, sha256: digest, size: size)
    do { try saveManifest(entries) } catch {
      try? FileManager.default.removeItem(at: dest)
      if displaced { try? FileManager.default.moveItem(at: aside, to: dest) }
      return .ioError("could not save manifest")
    }
    if displaced { try? FileManager.default.removeItem(at: aside) }
    for name in stale.keys {
      if let url = safeURL(name) { try? FileManager.default.removeItem(at: url) }
    }
    clearPending([d.episodeId])
    return .installed
  }

  nonisolated static func sha256Hex(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  // MARK: Manifest and sweep

  /// Run once, when the manifest is first loaded: audio files not in the manifest are unverified
  /// leftovers, and manifest entries whose file vanished are stale.
  private func sweep() {
    let fm = FileManager.default
    var entries = loadManifest()
    for name in Array(entries.keys) {
      if let url = safeURL(name), fm.fileExists(atPath: url.path) { continue }
      entries[name] = nil
    }
    for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
      let name = url.lastPathComponent
      if name == "manifest.json" || name == Self.pendingName || name == "Staging"
        || entries[name] != nil
      {
        continue
      }
      try? fm.removeItem(at: url)
    }
    if entries.count != loadManifest().count { try? saveManifest(entries) }
  }

  private func loadManifest() -> [String: Entry] {
    if let manifest { return manifest }
    let loaded =
      (try? Data(contentsOf: manifestURL)).flatMap {
        try? JSONDecoder().decode([String: Entry].self, from: $0)
      } ?? [:]
    manifest = loaded
    sweep()
    return manifest ?? loaded
  }

  /// In-memory state only changes once the write succeeded.
  private func saveManifest(_ entries: [String: Entry]) throws {
    let data = try JSONEncoder().encode(entries)
    try data.write(to: manifestURL, options: .atomic)
    manifest = entries
  }
}

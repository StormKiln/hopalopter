import Foundation
import MWPCore

@testable import MWPKit

/// In-memory implementation of the sync wire contract (docs/sync-wire-contract.md), reached
/// through `FakeSyncProtocol`. One family; LWW by (millisecond, deviceId); listens idempotent by
/// id; one feed item per key whose seq is bumped when a write wins (like `mwp.repo`).
/// `legacy` makes it the backend from before the `favourite` op: it neither names its op types in
/// `/sync` responses nor accepts a `favourite` (`invalid_op`, refusing the whole batch).
final class FakeSyncServer: @unchecked Sendable {
  enum Failure: Sendable {
    case status(Int, String)
    case network(URLError.Code)
  }

  struct Request: Sendable {
    let path: String
    let token: String?
    let cursor: Int?
    let ops: [SyncOp]
  }

  private struct Item {
    var seq: Int
    var raw: Data
    var lww: (ms: Int64, deviceId: String)?
  }

  let host: String
  /// The family this server is: what redeem and `device()` hand out.
  let familyId: String
  var apiBase: URL { URL(string: "https://\(host)/prod")! }
  let cdnBase = URL(string: "https://cdn.example.com")!

  private let lock = NSLock()
  private var items: [String: Item] = [:]
  private var nextSeq = 0
  private var tokens: [String: String] = [:]  // token -> deviceId
  private var codes: Set<String> = []
  private var failures: [Failure] = []
  private var _requests: [Request] = []
  private var _pageSize = 500
  private var _audioKey = String(repeating: "k", count: 32)
  private var _legacy = false
  private var _rejects: (@Sendable (SyncOp) -> Bool)?
  private var _beforeSync: (@Sendable (Int) async -> Void)?

  init(familyId: String = "fam") {
    self.familyId = familyId
    host = "t\(UUID().uuidString.lowercased().prefix(12)).example.com"
    FakeSyncProtocol.register(self)
  }

  deinit { FakeSyncProtocol.unregister(host) }

  func session() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [FakeSyncProtocol.self]
    return URLSession(configuration: cfg)
  }

  func api() -> SyncAPI { SyncAPI(session: session()) }

  // MARK: Configuration

  var pageSize: Int {
    get { lock.withLock { _pageSize } }
    set { lock.withLock { _pageSize = newValue } }
  }
  var audioKey: String {
    get { lock.withLock { _audioKey } }
    set { lock.withLock { _audioKey = newValue } }
  }
  var legacy: Bool {
    get { lock.withLock { _legacy } }
    set { lock.withLock { _legacy = newValue } }
  }
  /// Ops for which this returns true are refused with `invalid_op` at their index.
  func reject(_ f: @escaping @Sendable (SyncOp) -> Bool) { lock.withLock { _rejects = f } }
  /// Runs before each `/sync` is answered, with the 0-based index of that `/sync` request.
  func beforeSync(_ f: @escaping @Sendable (Int) async -> Void) {
    lock.withLock { _beforeSync = f }
  }
  /// Failures answered (in order) to the next `/sync` requests instead of handling them.
  func failNextSyncs(_ f: [Failure]) { lock.withLock { failures.append(contentsOf: f) } }

  func addCode(_ code: String) { lock.withLock { _ = codes.insert(code) } }

  /// Mints a device directly (skipping redeem): returns credentials for it.
  func device(cursor: Int = 0) -> SyncCredentials {
    let deviceId = UUID().uuidString.lowercased()
    let token = Self.newToken()
    lock.withLock { tokens[token] = deviceId }
    return SyncCredentials(
      apiBase: apiBase, familyId: familyId, deviceId: deviceId, token: token, cdnBase: cdnBase,
      audioKey: audioKey, cursor: cursor, lastSyncedAt: nil)
  }

  func revoke(_ token: String) { lock.withLock { _ = tokens.removeValue(forKey: token) } }

  /// Appends a raw (possibly undecodable) change to the feed.
  func injectRaw(_ json: String) {
    lock.withLock {
      nextSeq += 1
      items["raw#\(nextSeq)"] = Item(seq: nextSeq, raw: Data(json.utf8), lww: nil)
    }
  }

  /// Stores an op as if another device had uploaded it.
  func injectOp(_ op: SyncOp) { lock.withLock { _ = store(op) } }

  var requests: [Request] { lock.withLock { _requests } }
  var syncRequests: [Request] { requests.filter { $0.path == "/prod/sync" } }
  var feedCount: Int { lock.withLock { items.count } }

  // MARK: Handling

  func handle(_ request: URLRequest, body: Data) async -> (Int, Data) {
    let path = request.url?.path ?? ""
    let auth = request.value(forHTTPHeaderField: "Authorization")
    let token = auth.flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
    let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let cursor = obj?["cursor"] as? Int
    var ops: [SyncOp] = []
    if let raw = obj?["ops"] as? [Any] {
      for r in raw {
        guard let d = try? JSONSerialization.data(withJSONObject: r),
          let op = try? SyncOp.decoder.decode(SyncOp.self, from: d)
        else { return Self.error(400, "invalid_op") }
        ops.append(op)
      }
    }
    let (syncIndex, hook) = lock.withLock { () -> (Int, (@Sendable (Int) async -> Void)?) in
      _requests.append(Request(path: path, token: token, cursor: cursor, ops: ops))
      return (_requests.filter { $0.path == "/prod/sync" }.count - 1, _beforeSync)
    }
    switch path {
    case "/prod/pair/redeem": return redeem(obj)
    case "/prod/sync":
      if let hook { await hook(syncIndex) }
      return sync(token: token, cursor: cursor, ops: ops)
    default: return (404, Data(#"{"message":"Not Found"}"#.utf8))
    }
  }

  private func redeem(_ obj: [String: Any]?) -> (Int, Data) {
    lock.withLock {
      guard let code = obj?["code"] as? String, codes.remove(code) != nil else {
        return Self.error(400, "invalid_code")
      }
      let deviceId = UUID().uuidString.lowercased()
      let token = Self.newToken()
      tokens[token] = deviceId
      return Self.json([
        "familyId": familyId, "deviceId": deviceId, "token": token, "audioKey": _audioKey,
        "cdnBase": cdnBase.absoluteString,
      ])
    }
  }

  private func sync(token: String?, cursor: Int?, ops: [SyncOp]) -> (Int, Data) {
    lock.withLock {
      if !failures.isEmpty {
        switch failures.removeFirst() {
        case .status(let code, let body): return (code, Data(body.utf8))
        case .network(let code): return (Self.networkFailure, Data(String(code.rawValue).utf8))
        }
      }
      guard let token, let deviceId = tokens[token] else { return Self.error(401, "unauthorized") }
      guard let cursor, cursor >= 0 else { return Self.error(400, "invalid_cursor") }
      // All-or-nothing validation, like the handler.
      for (i, op) in ops.enumerated() {
        if _rejects?(op) == true { return Self.error(400, "invalid_op", index: i) }
        if _legacy, op.wireType == "favourite" { return Self.error(400, "invalid_op", index: i) }
        if op.deviceId != deviceId { return Self.error(400, "device_mismatch", index: i) }
      }
      let applied = ops.filter { store($0) }.count
      let sorted = items.values.filter { $0.seq > cursor }.sorted { $0.seq < $1.seq }
      let page = Array(sorted.prefix(_pageSize))
      let changes = page.map { try! JSONSerialization.jsonObject(with: $0.raw) }
      var body: [String: Any] = [
        "applied": applied, "changes": changes, "cursor": page.last?.seq ?? cursor,
        "hasMore": sorted.count > page.count, "audioKey": _audioKey,
      ]
      if !_legacy { body["opTypes"] = Self.opTypes }
      return Self.json(body)
    }
  }

  /// Caller holds the lock. Returns whether the op was stored (won LWW or new listen).
  private func store(_ op: SyncOp) -> Bool {
    let (key, lww) = Self.keyAndLww(op)
    if let old = items[key] {
      guard let new = lww, let o = old.lww else { return false }  // listen replay: no-op
      let wins = new.ms > o.ms || (new.ms == o.ms && new.deviceId > o.deviceId)
      guard wins else { return false }
    }
    nextSeq += 1
    let raw = try! SyncOp.encoder.encode(op)
    items[key] = Item(seq: nextSeq, raw: raw, lww: lww)
    return true
  }

  private static func keyAndLww(_ op: SyncOp) -> (String, (ms: Int64, deviceId: String)?) {
    switch op {
    case .profile(let v): return ("profile#\(v.id)", (epochMillis(v.updatedAt), v.deviceId))
    case .progress(let v):
      return ("progress#\(v.profileId)#\(v.episodeId)", (epochMillis(v.updatedAt), v.deviceId))
    case .state(let v): return ("state#\(v.profileId)", (epochMillis(v.updatedAt), v.deviceId))
    case .listen(let v): return ("listen#\(v.id.uuidString.lowercased())", nil)
    case .favourite(let v):
      return ("favourite#\(v.profileId)#\(v.episodeId)", (epochMillis(v.updatedAt), v.deviceId))
    }
  }

  /// What `mwp.wire.OP_TYPES` returns.
  static let opTypes = ["profile", "progress", "state", "listen", "favourite"]

  /// Status meaning "fail the request with the URLError code in the body".
  static let networkFailure = -1

  static func newToken() -> String {
    let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
    return String((0..<43).map { _ in chars.randomElement()! })
  }

  private static func json(_ obj: [String: Any]) -> (Int, Data) {
    (200, try! JSONSerialization.data(withJSONObject: obj))
  }

  private static func error(_ status: Int, _ code: String, index: Int? = nil) -> (Int, Data) {
    var obj: [String: Any] = ["error": code]
    if let index { obj["index"] = index }
    return (status, try! JSONSerialization.data(withJSONObject: obj))
  }
}

/// Routes requests to the `FakeSyncServer` registered for the URL's host. Status
/// `FakeSyncServer.networkFailure` means "fail with the URLError code in the body".
final class FakeSyncProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var servers: [String: FakeSyncServer] = [:]

  static func register(_ s: FakeSyncServer) { lock.withLock { servers[s.host] = s } }
  static func unregister(_ host: String) {
    lock.withLock { _ = servers.removeValue(forKey: host) }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      var buf = [UInt8](repeating: 0, count: 65536)
      while stream.hasBytesAvailable {
        let n = stream.read(&buf, maxLength: buf.count)
        if n <= 0 { break }
        body.append(buf, count: n)
      }
      stream.close()
    }
    let request = self.request
    let server = Self.lock.withLock { Self.servers[request.url?.host ?? ""] }
    let payload = body
    nonisolated(unsafe) let me = self
    nonisolated(unsafe) let client = self.client
    Task {
      guard let server else {
        client?.urlProtocol(me, didFailWithError: URLError(.cannotFindHost))
        return
      }
      let (status, data) = await server.handle(request, body: payload)
      if status == FakeSyncServer.networkFailure {
        let raw = Int(String(decoding: data, as: UTF8.self)) ?? URLError.Code.unknown.rawValue
        client?.urlProtocol(me, didFailWithError: URLError(URLError.Code(rawValue: raw)))
        return
      }
      let resp = HTTPURLResponse(
        url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"])!
      client?.urlProtocol(me, didReceive: resp, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(me, didLoad: data)
      client?.urlProtocolDidFinishLoading(me)
    }
  }

  override func stopLoading() {}
}

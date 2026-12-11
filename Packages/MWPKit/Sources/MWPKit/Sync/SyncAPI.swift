import Foundation
import MWPCore

public enum SyncAPIError: Error, Equatable, Sendable {
  /// Network failure, 429 gateway throttle or 5xx: retry with backoff.
  case retryable(String)
  case unauthorized
  case invalidCode
  case invalidDeviceName
  /// The server's own `rate_limited` (too many failed redeems): retry later with backoff.
  case rateLimited
  case rejectedOp(index: Int, code: String)
  /// A response or request the client cannot recover from by retrying.
  case badResponse(String)
}

public struct SyncResponse: Sendable {
  public let applied: Int
  /// One raw JSON object per change, so one undecodable op never fails the whole page.
  public let changes: [Data]
  public let cursor: Int
  public let hasMore: Bool
  public let audioKey: String
  /// The op types the backend accepts (`/sync` `opTypes`); nil when it does not say, which is
  /// every backend from before `favourite`.
  public let opTypes: Set<String>?
}

public struct SyncAPI: Sendable {
  public static let requestTimeout: TimeInterval = 20
  private let session: URLSession

  public init(session: URLSession = SyncAPI.makeSession()) { self.session = session }

  /// Ephemeral: no cookies, no disk cache, no credential storage.
  public static func makeSession() -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpCookieStorage = nil
    cfg.urlCache = nil
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.timeoutIntervalForRequest = requestTimeout
    return URLSession(configuration: cfg)
  }

  /// Refuses every redirect, so a bearer token is never replayed to another location.
  private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
  }

  // MARK: Endpoints

  public func redeem(_ link: PairingLink, deviceName: String) async throws -> SyncCredentials {
    struct Body: Encodable {
      let code: String
      let deviceName: String
    }
    let fallbackName = "iPhone"
    func attempt(_ name: String) async throws -> [String: Any] {
      let body = try Self.encode(Body(code: link.code, deviceName: name))
      return try await send("pair/redeem", base: link.apiBase, token: nil, body: body)
    }
    let name = PairingLink.sanitizedDeviceName(deviceName)
    let obj: [String: Any]
    do {
      obj = try await attempt(name)
    } catch SyncAPIError.invalidDeviceName where name != fallbackName {
      // Our Unicode tables can be newer or older than the server's, so a name we consider
      // valid may be refused. The code is only consumed on success: retry once with a name
      // that is plain ASCII.
      obj = try await attempt(fallbackName)
    }
    guard let familyId = Self.string(obj, "familyId"), let deviceId = Self.string(obj, "deviceId"),
      Self.isLowercaseUuid(deviceId),
      let token = Self.string(obj, "token"), Self.isValidToken(token),
      let audioKey = Self.string(obj, "audioKey"), Self.isValidAudioKey(audioKey),
      let cdnRaw = Self.string(obj, "cdnBase"), let cdn = URL(string: cdnRaw),
      Self.isAcceptableCdn(cdn, apiBase: link.apiBase)
    else { throw SyncAPIError.badResponse("redeem_shape") }
    return SyncCredentials(
      apiBase: link.apiBase, familyId: familyId, deviceId: deviceId, token: token, cdnBase: cdn,
      audioKey: audioKey, cursor: 0, lastSyncedAt: nil)
  }

  public func createPairingCode(_ c: SyncCredentials) async throws -> (
    code: String, expiresAt: Date
  ) {
    let obj = try await send("pair/codes", base: c.apiBase, token: c.token, body: nil)
    guard let code = Self.string(obj, "code"), code.count == 6,
      code.allSatisfy(PairingLink.alphabet.contains),
      let raw = Self.string(obj, "expiresAt"), let date = Self.parseDate(raw)
    else { throw SyncAPIError.badResponse("codes_shape") }
    return (code, date)
  }

  public func sync(_ c: SyncCredentials, ops: [SyncOp], cursor: Int) async throws -> SyncResponse {
    struct Body: Encodable {
      let cursor: Int
      let ops: [SyncOp]
    }
    let body = try Self.encode(Body(cursor: cursor, ops: ops), using: SyncOp.encoder)
    let obj = try await send("sync", base: c.apiBase, token: c.token, body: body)
    guard let applied = Self.int(obj["applied"]), applied >= 0,
      let cursor = Self.int(obj["cursor"]), cursor >= 0,
      let hasMore = Self.bool(obj["hasMore"]), let audioKey = Self.string(obj, "audioKey"),
      Self.isValidAudioKey(audioKey),
      let changes = obj["changes"] as? [Any]
    else { throw SyncAPIError.badResponse("sync_shape") }
    var raw: [Data] = []
    raw.reserveCapacity(changes.count)
    for change in changes {
      guard
        let data = try? JSONSerialization.data(
          withJSONObject: change, options: [.fragmentsAllowed, .sortedKeys])
      else { throw SyncAPIError.badResponse("sync_shape") }
      raw.append(data)
    }
    // Anything but a list of strings counts as "not said": hold back what we are unsure of.
    let opTypes = (obj["opTypes"] as? [Any]).flatMap { list -> Set<String>? in
      let names = list.compactMap { $0 as? String }
      return names.count == list.count ? Set(names) : nil
    }
    return SyncResponse(
      applied: applied, changes: raw, cursor: cursor, hasMore: hasMore, audioKey: audioKey,
      opTypes: opTypes)
  }

  // MARK: Transport

  private func send(_ path: String, base: URL, token: String?, body: Data?) async throws
    -> [String: Any]
  {
    guard let url = Self.endpoint(base, path) else { throw SyncAPIError.badResponse("bad_base") }
    var req = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    req.httpBody = body

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: req, delegate: NoRedirect())
    } catch let e as URLError where e.code == .cancelled {
      throw CancellationError()
    } catch let e as URLError {
      // Deliberately drops the underlying error: it can carry the full URL.
      throw SyncAPIError.retryable(Self.offlineCodes.contains(e.code) ? "offline" : "network")
    }
    guard let http = response as? HTTPURLResponse else { throw SyncAPIError.badResponse("no_http") }
    guard (200..<300).contains(http.statusCode) else {
      throw Self.mapFailure(http.statusCode, data)
    }
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      throw SyncAPIError.badResponse("not_json")
    }
    return obj
  }

  /// The device has no usable internet connection (as opposed to the server being unreachable).
  static let offlineCodes: Set<URLError.Code> = [
    .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff,
  ]

  static func mapFailure(_ status: Int, _ data: Data) -> SyncAPIError {
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let code = (obj?["error"] as? String).flatMap(safeCode)
    switch (status, code) {
    case (401, _): return .unauthorized
    case (429, "rate_limited"): return .rateLimited
    case (400, "invalid_code"): return .invalidCode
    case (400, "invalid_device_name"): return .invalidDeviceName
    case (400, "invalid_op"?), (400, "device_mismatch"?):
      if let index = int(obj?["index"]), index >= 0, let code {
        return .rejectedOp(index: index, code: code)
      }
      return .badResponse(code ?? "http_400")
    case (300..<400, _): return .badResponse("redirect")
    case (429, _), (500..<600, _): return .retryable("http_\(status)")
    default: return .badResponse(code ?? "http_\(status)")
    }
  }

  // MARK: Helpers

  /// Appends path components to the base, keeping any existing path such as `/prod`.
  static func endpoint(_ base: URL, _ path: String) -> URL? {
    guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
    var existing = c.path
    while existing.hasSuffix("/") { existing.removeLast() }
    c.path = existing + "/" + path
    return c.url
  }

  /// https, or loopback http only when the API base itself is loopback http (DEBUG pairing).
  private static func isAcceptableCdn(_ cdn: URL, apiBase: URL) -> Bool {
    let insecureOk = apiBase.scheme?.lowercased() == "http"
    return PairingLink.isAcceptableBase(cdn, allowInsecureLocalhost: insecureOk)
  }

  /// `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` in lowercase ASCII hex (the server's device ids).
  static func isLowercaseUuid(_ s: String) -> Bool {
    let bytes = Array(s.utf8)
    guard bytes.count == 36 else { return false }
    for (i, b) in bytes.enumerated() {
      if [8, 13, 18, 23].contains(i) {
        guard b == 45 else { return false }  // "-"
      } else {
        guard (b >= 48 && b <= 57) || (b >= 97 && b <= 102) else { return false }
      }
    }
    return true
  }

  /// URL-safe base64 of 32 bytes, unpadded.
  static func isValidToken(_ s: String) -> Bool {
    s.utf8.count == 43 && s.utf8.allSatisfy(isKeyByte)
  }

  static func isValidAudioKey(_ s: String) -> Bool {
    (16...128).contains(s.utf8.count) && s.utf8.allSatisfy(isKeyByte)
  }

  private static func isKeyByte(_ b: UInt8) -> Bool {
    (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
  }

  /// Error codes are lowercase snake_case; anything else is not echoed into error text.
  private static func safeCode(_ s: String) -> String? {
    guard (1...40).contains(s.utf8.count),
      s.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || $0 == 95 })
    else { return nil }
    return s
  }

  private static func encode<T: Encodable>(_ v: T, using enc: JSONEncoder? = nil) throws -> Data {
    let e =
      enc
      ?? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
      }()
    do { return try e.encode(v) } catch { throw SyncAPIError.badResponse("encode") }
  }

  private static func string(_ obj: [String: Any], _ key: String) -> String? {
    guard let s = obj[key] as? String, !s.isEmpty else { return nil }
    return s
  }

  private static func isBool(_ v: Any?) -> Bool {
    guard let n = v as? NSNumber else { return false }
    return CFGetTypeID(n) == CFBooleanGetTypeID()
  }

  private static func int(_ v: Any?) -> Int? {
    guard !isBool(v), let n = v as? NSNumber, Double(n.intValue) == n.doubleValue else {
      return nil
    }
    return n.intValue
  }

  private static func bool(_ v: Any?) -> Bool? { isBool(v) ? (v as? NSNumber)?.boolValue : nil }

  private static func parseDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
  }
}

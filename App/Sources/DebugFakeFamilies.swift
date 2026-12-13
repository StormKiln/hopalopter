#if DEBUG
  import Foundation
  import MWPCore
  import MWPKit

  /// DEBUG `-FakeFamilies`: the family service, in the app, for UI tests of joining and switching
  /// families (no backend needed). Reached through `SyncAPI`'s session only; nothing else in the
  /// app can see it.
  ///
  /// - `POST pair/redeem`: a code starting with `A` joins family A, with `B` family B; any other
  ///   is refused as `invalid_code`. Codes can be used again.
  /// - `POST sync`, family A: takes whatever is sent and says nothing new; with
  ///   `-FakeFamilyAOffline` it cannot be reached (so the device's changes stay queued).
  /// - `POST sync`, family B: has one listener, Milo, and answers any request that carries a change
  ///   with a server error: nothing of another family was ever meant to reach it, so a sync that
  ///   ends "Synced just now" had no change to send.
  enum DebugFakeFamilies {
    static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-FakeFamilies") }
    static var aIsOffline: Bool {
      ProcessInfo.processInfo.arguments.contains("-FakeFamilyAOffline")
    }

    static func api() -> SyncAPI {
      let cfg = URLSessionConfiguration.ephemeral
      cfg.protocolClasses = [DebugFakeFamilyProtocol.self]
      cfg.timeoutIntervalForRequest = SyncAPI.requestTimeout
      return SyncAPI(session: URLSession(configuration: cfg))
    }
  }

  final class DebugFakeFamilyProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var familyByToken: [String: String] = [:]
    private static let audioKey = String(repeating: "k", count: 32)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let request = self.request
      let body = Self.body(of: request)
      switch Self.handle(path: request.url?.path ?? "", request: request, body: body) {
      case .failure(let code):
        client?.urlProtocol(self, didFailWithError: URLError(code))
      case .response(let status, let object):
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        let response = HTTPURLResponse(
          url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
      }
    }

    override func stopLoading() {}

    private enum Outcome {
      case response(Int, [String: Any])
      case failure(URLError.Code)
    }

    private static func handle(path: String, request: URLRequest, body: [String: Any]?)
      -> Outcome
    {
      if path.hasSuffix("/pair/redeem") {
        guard let code = body?["code"] as? String, let first = code.first,
          first == "A" || first == "B"
        else { return .response(400, ["error": "invalid_code"]) }
        let family = first == "A" ? "family-a" : "family-b"
        let token = String(
          (0..<43).map { _ in
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_".randomElement()!
          })
        lock.withLock { familyByToken[token] = family }
        return .response(
          200,
          [
            "familyId": family, "deviceId": UUID().uuidString.lowercased(), "token": token,
            "audioKey": audioKey, "cdnBase": "http://127.0.0.1:9/cdn",
          ])
      }
      guard path.hasSuffix("/sync") else { return .response(404, ["error": "not_found"]) }
      let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
      let token = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)) : ""
      guard let family = lock.withLock({ familyByToken[token] }) else {
        return .response(401, ["error": "unauthorized"])
      }
      let ops = body?["ops"] as? [Any] ?? []
      let cursor = body?["cursor"] as? Int ?? 0
      var answer: [String: Any] = [
        "applied": ops.count, "changes": [Any](), "cursor": cursor, "hasMore": false,
        "audioKey": audioKey, "opTypes": ["profile", "progress", "state", "listen", "favourite"],
      ]
      if family == "family-a" {
        return DebugFakeFamilies.aIsOffline ? .failure(.notConnectedToInternet) : .response(200, answer)
      }
      guard ops.isEmpty else { return .response(500, ["error": "unexpected_change"]) }
      if cursor < 1 {
        answer["changes"] = [milo]
        answer["cursor"] = 1
      }
      return .response(200, answer)
    }

    /// Family B's one listener, as the service sends it.
    private static var milo: Any {
      let profile = Profile(
        id: "bbbbbbbb-0000-4000-8000-000000000001", name: "Milo",
        avatar: Avatar(symbol: "🦊", colorHex: "#F6D6A8"), sortOrder: 0,
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
        deviceId: "bbbbbbbb-0000-4000-8000-0000000000ff", deleted: false, kind: .kid)
      let data = (try? SyncOp.encoder.encode(SyncOp.profile(profile))) ?? Data()
      return (try? JSONSerialization.jsonObject(with: data)) ?? [String: Any]()
    }

    private static func body(of request: URLRequest) -> [String: Any]? {
      var data = request.httpBody ?? Data()
      if let stream = request.httpBodyStream {
        stream.open()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while stream.hasBytesAvailable {
          let n = stream.read(&buffer, maxLength: buffer.count)
          if n <= 0 { break }
          data.append(buffer, count: n)
        }
        stream.close()
      }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
  }
#endif

import Foundation
import MWPCore
import Testing

@testable import MWPKit

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  struct Reply {
    var status = 200
    var body = Data()
    var error: URLError?
    var headers: [String: String] = [:]
  }
  nonisolated(unsafe) static var handler: (@Sendable (URLRequest, Data) -> Reply)?
  nonisolated(unsafe) static var seen: [(URLRequest, Data)] = []
  static let lock = NSLock()

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      var buf = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let n = stream.read(&buf, maxLength: buf.count)
        if n <= 0 { break }
        body.append(buf, count: n)
      }
      stream.close()
    }
    let handler = Self.lock.withLock {
      Self.seen.append((request, body))
      return Self.handler
    }
    let reply = handler?(request, body) ?? Reply(status: 500)
    if let e = reply.error {
      client?.urlProtocol(self, didFailWithError: e)
      return
    }
    let resp = HTTPURLResponse(
      url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"].merging(reply.headers) { $1 })!
    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: reply.body)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@Suite(.serialized) struct SyncAPITests {
  private func api(_ reply: @escaping @Sendable (URLRequest, Data) -> StubURLProtocol.Reply)
    -> SyncAPI
  {
    StubURLProtocol.lock.withLock {
      StubURLProtocol.handler = reply
      StubURLProtocol.seen = []
    }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [StubURLProtocol.self]
    return SyncAPI(session: URLSession(configuration: cfg))
  }

  private func json(_ s: String, status: Int = 200) -> StubURLProtocol.Reply {
    .init(status: status, body: Data(s.utf8))
  }

  private var seen: [(URLRequest, Data)] { StubURLProtocol.lock.withLock { StubURLProtocol.seen } }

  static let tok = String(repeating: "a", count: 43)
  static let dev = "0f8e6a3c-1b2d-4c5e-8f90-a1b2c3d4e5f6"
  static let key = String(repeating: "k", count: 32)
  static let key2 = String(repeating: "n", count: 32)
  private let hosts: Set<String> = ["x.example.com", "127.0.0.1"]
  private let base = URL(string: "https://x.example.com/prod")!
  private func link() -> PairingLink {
    PairingLink(code: "ABC234", apiBase: base, allowedHosts: hosts)!
  }
  private func creds(_ base: URL? = nil) -> SyncCredentials {
    SyncCredentials(
      apiBase: base ?? self.base, familyId: "f", deviceId: "d", token: "TOK-123",
      cdnBase: URL(string: "https://cdn.example.com")!, audioKey: "k", cursor: 5,
      lastSyncedAt: nil)
  }

  // MARK: happy paths

  @Test func redeemHappyPath() async throws {
    let api = api { _, _ in
      self.json(
        #"{"familyId":"fam","deviceId":"\#(Self.dev)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"https://cdn.example.com"}"#
      )
    }
    let c = try await api.redeem(link(), deviceName: "Ivy's iPad")
    #expect(
      c.familyId == "fam" && c.deviceId == Self.dev && c.token == Self.tok && c.audioKey == Self.key
    )
    #expect(c.cdnBase == URL(string: "https://cdn.example.com"))
    #expect(c.apiBase == base)
    #expect(c.cursor == 0 && c.lastSyncedAt == nil)
    let (req, body) = try #require(seen.first)
    #expect(req.url == URL(string: "https://x.example.com/prod/pair/redeem"))
    #expect(req.httpMethod == "POST")
    #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(req.timeoutInterval == 20)
    let obj = try JSONSerialization.jsonObject(with: body) as? [String: String]
    #expect(obj == ["code": "ABC234", "deviceName": "Ivy's iPad"])
  }

  @Test func redeemSanitisesDeviceName() async throws {
    let api = api { _, _ in
      self.json(
        #"{"familyId":"f","deviceId":"\#(Self.dev)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"https://c.example.com"}"#
      )
    }
    _ = try await api.redeem(link(), deviceName: "  ")
    let obj = try JSONSerialization.jsonObject(with: seen[0].1) as? [String: String]
    #expect(obj?["deviceName"] == "iPhone")
  }

  @Test func redeemRejectsBadCdnBase() async {
    for cdn in ["http://cdn.example.com", "https://cdn.example.com?x=1", "", "ftp://c.example.com"]
    {
      let api = api { _, _ in
        self.json(
          #"{"familyId":"f","deviceId":"\#(Self.dev)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"\#(cdn)"}"#
        )
      }
      await #expect(throws: SyncAPIError.self) {
        try await api.redeem(self.link(), deviceName: "x")
      }
    }
  }

  /// The server issues lowercase UUIDs; anything else would be stamped on every op we upload.
  @Test func redeemRejectsDeviceIdThatIsNotALowercaseUuid() async {
    let bad = [
      "dev", Self.dev.uppercased(), Self.dev + "0", String(Self.dev.dropLast()) + "g",
      "0f8e6a3c1b2d4c5e8f90a1b2c3d4e5f6", "0f8e6a3c-1b2d-4c5e-8f90-a1b2c3d4e5f\u{0660}",
      "{\(Self.dev)}",
    ]
    for id in bad {
      let api = api { _, _ in
        self.json(
          #"{"familyId":"f","deviceId":"\#(id)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"https://c.example.com"}"#
        )
      }
      await #expect(throws: SyncAPIError.badResponse("redeem_shape"), "\(id)") {
        try await api.redeem(self.link(), deviceName: "x")
      }
    }
  }

  @Test func redeemAllowsLoopbackCdnOnlyWhenApiIsLoopbackHttp() async throws {
    let local = PairingLink(
      url: URL(string: "mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1%3A8787")!,
      allowedHosts: hosts, allowInsecureLocalhost: true)!
    let api = api { _, _ in
      self.json(
        #"{"familyId":"f","deviceId":"\#(Self.dev)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"http://127.0.0.1:8788"}"#
      )
    }
    let c = try await api.redeem(local, deviceName: "x")
    #expect(c.cdnBase == URL(string: "http://127.0.0.1:8788"))
    #expect(seen[0].0.url == URL(string: "http://127.0.0.1:8787/pair/redeem"))
  }

  @Test func redeemMissingFieldIsBadResponse() async {
    let api = api { _, _ in
      self.json(#"{"familyId":"f","deviceId":"\#(Self.dev)","token":"\#(Self.tok)"}"#)
    }
    await #expect(throws: SyncAPIError.self) { try await api.redeem(self.link(), deviceName: "x") }
  }

  @Test func createPairingCodeHappyPath() async throws {
    let api = api { _, _ in
      self.json(#"{"code":"QWERT2","expiresAt":"2026-12-08T10:10:00.123Z"}"#)
    }
    let r = try await api.createPairingCode(creds())
    #expect(r.code == "QWERT2")
    #expect(r.expiresAt == Date(timeIntervalSince1970: 1_796_724_600.123))
    let (req, body) = try #require(seen.first)
    #expect(req.url == URL(string: "https://x.example.com/prod/pair/codes"))
    #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer TOK-123")
    #expect(!req.url!.absoluteString.contains("TOK-123"))
    #expect(body.isEmpty)
    #expect(req.timeoutInterval == 20)
  }

  @Test func createPairingCodeBadDateOrCodeIsBadResponse() async {
    for body in [
      #"{"code":"QWERT2","expiresAt":"nope"}"#,
      #"{"code":"QWERT0","expiresAt":"2026-12-08T10:10:00.000Z"}"#,
      #"{"code":"QWERT2"}"#,
    ] {
      let api = api { _, _ in self.json(body) }
      await #expect(throws: SyncAPIError.self) { try await api.createPairingCode(self.creds()) }
    }
  }

  private func sampleOp() -> SyncOp {
    .state(
      ProfileState(
        profileId: "p", lastEpisodeId: "e", updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
        deviceId: "d"))
  }

  @Test func syncHappyPath() async throws {
    let change =
      #"{"type":"state","data":{"profileId":"p","lastEpisodeId":"e","updatedAt":"2026-12-08T10:00:00.000Z","deviceId":"o"}}"#
    let api = api { _, _ in
      self.json(
        #"{"applied":1,"changes":[\#(change),{"type":"mystery","data":{"a":1}}],"cursor":9,"hasMore":true,"audioKey":"\#(Self.key2)"}"#
      )
    }
    let r = try await api.sync(creds(), ops: [sampleOp()], cursor: 5)
    #expect(r.applied == 1 && r.cursor == 9 && r.hasMore && r.audioKey == Self.key2)
    #expect(r.changes.count == 2)
    let first = try SyncOp.decoder.decode(SyncOp.self, from: r.changes[0])
    if case .state(let s) = first { #expect(s.deviceId == "o") } else { Issue.record("not state") }
    // unknown op stays raw; the caller decides to skip it
    #expect((try? SyncOp.decoder.decode(SyncOp.self, from: r.changes[1])) == nil)

    let (req, body) = try #require(seen.first)
    #expect(req.url == URL(string: "https://x.example.com/prod/sync"))
    #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer TOK-123")
    #expect(!req.url!.absoluteString.contains("TOK-123"))
    let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(obj["cursor"] as? Int == 5)
    let ops = try #require(obj["ops"] as? [[String: Any]])
    #expect(ops.count == 1 && ops[0]["type"] as? String == "state")
    let expected = try SyncOp.encoder.encode(sampleOp())
    let sent = try JSONSerialization.data(withJSONObject: ops[0], options: [.sortedKeys])
    #expect(sent == expected)
  }

  @Test func syncEmptyOpsStillSendsArray() async throws {
    let api = api { _, _ in
      self.json(#"{"applied":0,"changes":[],"cursor":5,"hasMore":false,"audioKey":"\#(Self.key)"}"#)
    }
    let r = try await api.sync(creds(), ops: [], cursor: 5)
    #expect(r.changes.isEmpty && !r.hasMore)
    let obj = try JSONSerialization.jsonObject(with: seen[0].1) as? [String: Any]
    #expect((obj?["ops"] as? [Any])?.count == 0)
  }

  @Test func syncReadsTheServersOpTypesAndTreatsAnythingElseAsNone() async throws {
    func opTypes(_ field: String) async throws -> Set<String>? {
      let api = api { _, _ in
        self.json(
          #"{"applied":0,"changes":[],"cursor":5,"hasMore":false,"audioKey":"\#(Self.key)"\#(field)}"#
        )
      }
      return try await api.sync(creds(), ops: [], cursor: 5).opTypes
    }
    #expect(
      try await opTypes(#","opTypes":["profile","favourite"]"#) == ["profile", "favourite"])
    #expect(try await opTypes("") == nil)  // a backend from before the field existed
    #expect(try await opTypes(#","opTypes":"favourite""#) == nil)
    #expect(try await opTypes(#","opTypes":["favourite",3]"#) == nil)
  }

  @Test func syncMalformedResponsesAreBadResponse() async {
    for body in [
      "[]", #"{"applied":1}"#,
      #"{"applied":true,"changes":[],"cursor":1,"hasMore":false,"audioKey":"\#(Self.key)"}"#,
      #"{"applied":0,"changes":[],"cursor":1,"hasMore":1,"audioKey":"\#(Self.key)"}"#,
      #"{"applied":0,"changes":{},"cursor":1,"hasMore":false,"audioKey":"\#(Self.key)"}"#,
      #"{"applied":0,"changes":[],"cursor":-1,"hasMore":false,"audioKey":"\#(Self.key)"}"#,
      #"{"applied":0,"changes":[],"cursor":1,"hasMore":false,"audioKey":""}"#, "not json",
    ] {
      let api = api { _, _ in self.json(body) }
      await #expect(throws: SyncAPIError.self, "\(body)") {
        try await api.sync(self.creds(), ops: [], cursor: 0)
      }
    }
  }

  // MARK: error mapping

  private func syncError(_ reply: StubURLProtocol.Reply) async -> SyncAPIError? {
    let api = api { _, _ in reply }
    do {
      _ = try await api.sync(creds(), ops: [], cursor: 0)
      return nil
    } catch { return error as? SyncAPIError }
  }

  @Test func mapsAppErrors() async {
    #expect(await syncError(json(#"{"error":"unauthorized"}"#, status: 401)) == .unauthorized)
    #expect(await syncError(json(#"{"message":"Unauthorized"}"#, status: 401)) == .unauthorized)
    #expect(
      await syncError(json(#"{"error":"invalid_op","index":3}"#, status: 400))
        == .rejectedOp(index: 3, code: "invalid_op"))
    #expect(
      await syncError(json(#"{"error":"device_mismatch","index":0}"#, status: 400))
        == .rejectedOp(index: 0, code: "device_mismatch"))
    #expect(await syncError(json(#"{"error":"rate_limited"}"#, status: 429)) == .rateLimited)
    #expect(await syncError(json(#"{"error":"internal"}"#, status: 500)) == .retryable("http_500"))
  }

  @Test func rejectedOpWithoutIndexIsBadResponse() async {
    let e = await syncError(json(#"{"error":"invalid_op"}"#, status: 400))
    #expect(e == .badResponse("invalid_op"))
  }

  @Test func redeemMapsCodeAndNameErrors() async {
    for (body, expected) in [
      (#"{"error":"invalid_code"}"#, SyncAPIError.invalidCode),
      (#"{"error":"invalid_device_name"}"#, .invalidDeviceName),
      (#"{"error":"rate_limited"}"#, .rateLimited),
    ] {
      let api = api { _, _ in self.json(body, status: expected == .rateLimited ? 429 : 400) }
      do {
        _ = try await api.redeem(link(), deviceName: "x")
        Issue.record("expected throw")
      } catch { #expect(error as? SyncAPIError == expected) }
    }
  }

  @Test func mapsGatewayShapes() async {
    #expect(
      await syncError(json(#"{"message":"Too Many Requests"}"#, status: 429))
        == .retryable("http_429"))
    for s in [500, 502, 503, 504] {
      #expect(
        await syncError(json(#"{"message":"Service Unavailable"}"#, status: s))
          == .retryable("http_\(s)"))
    }
    // non-JSON 502 (HTML)
    #expect(
      await syncError(.init(status: 502, body: Data("<html>Bad Gateway</html>".utf8)))
        == .retryable("http_502"))
    // empty body
    #expect(await syncError(.init(status: 503)) == .retryable("http_503"))
    // gateway 404
    #expect(
      await syncError(json(#"{"message":"Not Found"}"#, status: 404)) == .badResponse("http_404"))
  }

  @Test func mapsTooLargeAndUnknown4xxToBadResponse() async {
    #expect(
      await syncError(json(#"{"error":"too_many_ops"}"#, status: 413))
        == .badResponse("too_many_ops"))
    #expect(
      await syncError(json(#"{"error":"too_large"}"#, status: 413)) == .badResponse("too_large"))
    #expect(await syncError(.init(status: 413)) == .badResponse("http_413"))
    #expect(
      await syncError(json(#"{"error":"invalid_cursor"}"#, status: 400))
        == .badResponse("invalid_cursor"))
    #expect(
      await syncError(json(#"{"error":"method_not_allowed"}"#, status: 405))
        == .badResponse("method_not_allowed"))
    #expect(await syncError(json(#"{"error":"weird"}"#, status: 418)) == .badResponse("weird"))
    // hostile error text is not echoed
    #expect(
      await syncError(json(#"{"error":"Bearer TOK-123 leaked!"}"#, status: 418))
        == .badResponse("http_418"))
  }

  @Test func mapsNetworkErrorsToRetryable() async {
    for code in [
      URLError.Code.timedOut, .notConnectedToInternet, .networkConnectionLost,
      .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
    ] {
      let e = await syncError(.init(error: URLError(code)))
      guard case .retryable = e else {
        Issue.record("\(code) -> \(String(describing: e))")
        continue
      }
    }
  }

  @Test func marksNoInternetAsOffline() async {
    for code in [URLError.Code.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff] {
      #expect(await syncError(.init(error: URLError(code))) == .retryable("offline"))
    }
    #expect(await syncError(.init(error: URLError(.timedOut))) == .retryable("network"))
  }

  @Test func errorsNeverContainTokenOrUrl() async {
    let e = await syncError(
      .init(
        error: URLError(
          .timedOut,
          userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: "https://x.example.com/prod/sync?t=TOK-123")!
          ])))
    #expect(!"\(String(describing: e))".contains("TOK-123"))
    #expect(!"\(String(describing: e))".contains("x.example.com"))
  }

  @Test func apiBaseWithTrailingSlashAndNoPath() async throws {
    let api = api { _, _ in self.json(#"{"code":"QWERT2","expiresAt":"2026-12-08T10:10:00.000Z"}"#)
    }
    _ = try await api.createPairingCode(creds(URL(string: "https://x.example.com/")!))
    #expect(seen[0].0.url == URL(string: "https://x.example.com/pair/codes"))
    _ = try await api.createPairingCode(creds(URL(string: "https://x.example.com/prod/")!))
    #expect(seen[1].0.url == URL(string: "https://x.example.com/prod/pair/codes"))
  }

  @Test func invalidTokenOrAudioKeyIsBadResponse() async {
    let good = #""familyId":"f","deviceId":"\#(Self.dev)","cdnBase":"https://c.example.com""#
    let badTokens = ["T", String(repeating: "a", count: 44), String(repeating: "+", count: 43)]
    for tok in badTokens {
      let api = api { _, _ in
        self.json(#"{\#(good),"token":"\#(tok)","audioKey":"\#(Self.key)"}"#)
      }
      await #expect(throws: SyncAPIError.badResponse("redeem_shape")) {
        try await api.redeem(self.link(), deviceName: "x")
      }
    }
    for key in ["short", String(repeating: "k", count: 129), "has space 12345678"] {
      let api = api { _, _ in
        self.json(#"{\#(good),"token":"\#(Self.tok)","audioKey":"\#(key)"}"#)
      }
      await #expect(throws: SyncAPIError.badResponse("redeem_shape")) {
        try await api.redeem(self.link(), deviceName: "x")
      }
      let api2 = api2Sync(key)
      await #expect(throws: SyncAPIError.badResponse("sync_shape")) {
        try await api2.sync(self.creds(), ops: [], cursor: 0)
      }
    }
  }

  private func api2Sync(_ key: String) -> SyncAPI {
    api { _, _ in
      self.json(#"{"applied":0,"changes":[],"cursor":1,"hasMore":false,"audioKey":"\#(key)"}"#)
    }
  }

  @Test func redeemRetriesOnceWithFallbackNameOnInvalidDeviceName() async throws {
    let counter = StubURLProtocol.lock
    _ = counter
    let api = api { _, body in
      let name = (try? JSONSerialization.jsonObject(with: body) as? [String: String])?["deviceName"]
      if name == "iPhone" {
        return self.json(
          #"{"familyId":"f","deviceId":"\#(Self.dev)","token":"\#(Self.tok)","audioKey":"\#(Self.key)","cdnBase":"https://c.example.com"}"#
        )
      }
      return self.json(#"{"error":"invalid_device_name"}"#, status: 400)
    }
    let c = try await api.redeem(link(), deviceName: "Ivy's iPad")
    #expect(c.deviceId == Self.dev)
    #expect(seen.count == 2)
    let names = try seen.map {
      try #require(try JSONSerialization.jsonObject(with: $0.1) as? [String: String])["deviceName"]
    }
    #expect(names == ["Ivy's iPad", "iPhone"])
  }

  @Test func redeemDoesNotRetryWhenAlreadyFallbackName() async {
    let api = api { _, _ in self.json(#"{"error":"invalid_device_name"}"#, status: 400) }
    await #expect(throws: SyncAPIError.invalidDeviceName) {
      try await api.redeem(self.link(), deviceName: "  ")
    }
    #expect(seen.count == 1)
  }

  @Test func redirectsAreRefused() async {
    let reply = StubURLProtocol.Reply(
      status: 302, headers: ["Location": "https://evil.example.com/sync"])
    let api = api { _, _ in reply }
    await #expect(throws: SyncAPIError.badResponse("redirect")) {
      try await api.sync(self.creds(), ops: [], cursor: 0)
    }
    #expect(seen.count == 1)
  }

  @Test func defaultSessionIsEphemeral() {
    let cfg = SyncAPI.makeSession().configuration
    #expect(cfg.httpCookieStorage == nil)
    #expect(cfg.urlCache == nil)
  }
}

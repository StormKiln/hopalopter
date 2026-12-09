import Foundation

/// A validated pairing link: `mwp://pair?code=XXXXXX&api=<urlencoded https API base>`.
public struct PairingLink: Equatable, Sendable {
  public let code: String
  public let apiBase: URL

  static let alphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
  static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

  /// `allowedHosts` is an exact (case-insensitive) match on the API host; an empty set rejects
  /// every link. Loopback `http` additionally needs `allowInsecureLocalhost` (DEBUG only).
  public init?(url: URL, allowedHosts: Set<String>, allowInsecureLocalhost: Bool) {
    guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
      comps.scheme?.lowercased() == "mwp", comps.host?.lowercased() == "pair",
      comps.user == nil, comps.password == nil
    else { return nil }
    let items = comps.queryItems ?? []
    let codes = items.filter { $0.name == "code" }
    let apis = items.filter { $0.name == "api" }
    guard codes.count == 1, apis.count == 1, let rawCode = codes[0].value,
      let rawApi = apis[0].value, let api = URL(string: rawApi)
    else { return nil }
    self.init(
      code: rawCode, apiBase: api, allowedHosts: allowedHosts,
      allowInsecureLocalhost: allowInsecureLocalhost)
  }

  public init?(url: URL, policy: PairingPolicy) {
    self.init(
      url: url, allowedHosts: policy.allowedHosts,
      allowInsecureLocalhost: policy.allowInsecureLocalhost)
  }

  public init?(code: String, apiBase: URL, policy: PairingPolicy) {
    self.init(
      code: code, apiBase: apiBase, allowedHosts: policy.allowedHosts,
      allowInsecureLocalhost: policy.allowInsecureLocalhost)
  }

  public init?(
    code: String, apiBase: URL, allowedHosts: Set<String>, allowInsecureLocalhost: Bool = false
  ) {
    let normalised = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let hosts = Set(allowedHosts.map { $0.lowercased() })
    guard normalised.count == 6, normalised.allSatisfy(Self.alphabet.contains),
      Self.isAcceptableBase(apiBase, allowInsecureLocalhost: allowInsecureLocalhost),
      let host = URLComponents(url: apiBase, resolvingAgainstBaseURL: false)?.host,
      hosts.contains(Self.bareHost(host))
    else { return nil }
    self.code = normalised
    self.apiBase = apiBase
  }

  /// `https` (or loopback `http` when allowed), a host, no userinfo, no query, no fragment.
  static func isAcceptableBase(_ url: URL, allowInsecureLocalhost: Bool) -> Bool {
    guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = c.scheme?.lowercased(), let host = c.host, !host.isEmpty,
      c.user == nil, c.password == nil, c.query == nil, c.fragment == nil
    else { return false }
    switch scheme {
    case "https": return true
    case "http":
      return allowInsecureLocalhost && isLoopback(host)
    default: return false
    }
  }

  static func isLoopback(_ host: String) -> Bool { loopbackHosts.contains(bareHost(host)) }

  /// Lowercased host without IPv6 brackets.
  static func bareHost(_ host: String) -> String {
    var h = host.lowercased()
    if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
    return h
  }

  /// Device name as the contract wants it: NFC, trimmed, no Cc/Cf (except ZWJ and VS16),
  /// Cs/Co/Cn/Zl/Zp, at most 40 unicode scalars; "iPhone" when nothing is left.
  public static func sanitizedDeviceName(_ raw: String) -> String {
    let allowedFormat: Set<Unicode.Scalar> = ["\u{200D}", "\u{FE0F}"]
    var scalars = String.UnicodeScalarView()
    for s in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
      switch s.properties.generalCategory {
      case .control, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
        continue
      case .format where !allowedFormat.contains(s):
        continue
      default:
        scalars.append(s)
      }
    }
    func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    let capped = String(String.UnicodeScalarView(trim(String(scalars)).unicodeScalars.prefix(40)))
    let result = trim(capped)
    return result.isEmpty ? "iPhone" : result
  }
}

/// Which API hosts this build may pair with. A malicious `mwp://` link must not be able to point
/// the app (and the bearer token it later sends) at an arbitrary server.
public struct PairingPolicy: Equatable, Sendable {
  public static let infoPlistKey = "MWPAllowedAPIHosts"

  public var allowedHosts: Set<String>
  public var allowInsecureLocalhost: Bool

  public init(allowedHosts: Set<String>, allowInsecureLocalhost: Bool = false) {
    self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
    self.allowInsecureLocalhost = allowInsecureLocalhost
  }

  /// Reads `MWPAllowedAPIHosts` (an array of strings, or a space-separated string as filled in
  /// from the xcconfig `MWP_ALLOWED_API_HOSTS`). Loopback `http` is allowed in DEBUG builds only.
  public static func fromInfoPlist(bundle: Bundle = .main) -> PairingPolicy {
    #if DEBUG
      let insecure = true
    #else
      let insecure = false
    #endif
    return PairingPolicy(
      allowedHosts: hosts(from: bundle.object(forInfoDictionaryKey: infoPlistKey)),
      allowInsecureLocalhost: insecure)
  }

  static func hosts(from value: Any?) -> Set<String> {
    let raw: [String]
    switch value {
    case let list as [String]: raw = list
    case let text as String: raw = text.split(whereSeparator: \.isWhitespace).map(String.init)
    default: return []
    }
    // An unexpanded "$(VAR)" placeholder means the variable was never defined.
    return Set(
      raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty && !$0.hasPrefix("$(") })
  }
}

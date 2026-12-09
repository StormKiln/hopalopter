import Foundation
import Testing

@testable import MWPKit

@Suite struct PairingLinkTests {
  private func link(_ s: String, insecure: Bool = false) -> PairingLink? {
    PairingLink(
      url: URL(string: s)!, allowedHosts: ["x.example.com", "127.0.0.1", "localhost", "::1"],
      allowInsecureLocalhost: insecure)
  }

  private let hosts: Set<String> = ["x.example.com"]

  @Test func parsesValidLinkAndNormalisesCode() {
    let l = link("mwp://pair?code=abc234&api=https%3A%2F%2Fx.example.com%2Fprod")
    #expect(l?.code == "ABC234")
    #expect(l?.apiBase == URL(string: "https://x.example.com/prod"))
    #expect(link("mwp://pair?code=ABC234&api=https%3A%2F%2Fx.example.com")?.code == "ABC234")
  }

  @Test func trimsCode() {
    #expect(link("mwp://pair?code=%20abc234%20&api=https%3A%2F%2Fx.example.com")?.code == "ABC234")
  }

  @Test func rejectsBadCodes() {
    let api = "&api=https%3A%2F%2Fx.example.com"
    #expect(link("mwp://pair?code=ABC23" + api) == nil)  // 5 chars
    #expect(link("mwp://pair?code=ABC2345" + api) == nil)  // 7 chars
    #expect(link("mwp://pair?code=ABCDE0" + api) == nil)  // 0 not in alphabet
    #expect(link("mwp://pair?code=ABCDEI" + api) == nil)  // I
    #expect(link("mwp://pair?code=ABCDEL" + api) == nil)  // L
    #expect(link("mwp://pair?code=ABCDEO" + api) == nil)  // O
    #expect(link("mwp://pair?code=ABCDE1" + api) == nil)  // 1
    #expect(link("mwp://pair?code=" + api) == nil)
    #expect(link("mwp://pair?" + String(api.dropFirst())) == nil)  // no code
  }

  @Test func rejectsWrongSchemeHostOrMissingApi() {
    #expect(link("https://pair?code=ABC234&api=https%3A%2F%2Fx.example.com") == nil)
    #expect(link("mwp://other?code=ABC234&api=https%3A%2F%2Fx.example.com") == nil)
    #expect(link("mwp://pair?code=ABC234") == nil)
    #expect(link("mwp://pair?code=ABC234&api=") == nil)
    #expect(
      link("mwp://pair?code=ABC234&code=ABC235&api=https%3A%2F%2Fx.example.com") == nil)
  }

  @Test func apiMustBeHttpsUnlessLocalhostAllowed() {
    let http = "mwp://pair?code=ABC234&api=http%3A%2F%2Fx.example.com"
    #expect(link(http) == nil)
    #expect(link(http, insecure: true) == nil)
    let local = "mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1%3A8787"
    #expect(link(local) == nil)
    #expect(link(local, insecure: true)?.apiBase == URL(string: "http://127.0.0.1:8787"))
    #expect(
      link("mwp://pair?code=ABC234&api=http%3A%2F%2Flocalhost%3A8787", insecure: true) != nil)
    #expect(
      link("mwp://pair?code=ABC234&api=http%3A%2F%2F%5B%3A%3A1%5D%3A8787", insecure: true) != nil)
    #expect(
      link("mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1.evil.com", insecure: true) == nil)
    #expect(link("mwp://pair?code=ABC234&api=ftp%3A%2F%2Fx.example.com", insecure: true) == nil)
  }

  @Test func apiRejectsUserinfoQueryFragmentAndGarbage() {
    for api in [
      "https%3A%2F%2Fu%3Ap%40x.example.com", "https%3A%2F%2Fx.example.com%3Fa%3D1",
      "https%3A%2F%2Fx.example.com%23f", "not%20a%20url", "https%3A%2F%2F",
    ] {
      #expect(link("mwp://pair?code=ABC234&api=\(api)") == nil, "\(api)")
    }
  }

  @Test func initFromCodeAndBase() {
    #expect(
      PairingLink(
        code: "abc234", apiBase: URL(string: "https://x.example.com")!, allowedHosts: hosts)?.code
        == "ABC234")
    #expect(
      PairingLink(
        code: "ABC230", apiBase: URL(string: "https://x.example.com")!, allowedHosts: hosts) == nil)
    #expect(
      PairingLink(
        code: "ABC234", apiBase: URL(string: "http://x.example.com")!, allowedHosts: hosts) == nil)
    #expect(
      PairingLink(
        code: "ABC234", apiBase: URL(string: "https://x.example.com/?q=1")!, allowedHosts: hosts)
        == nil)
  }

  @Test func sanitisesDeviceNames() {
    #expect(PairingLink.sanitizedDeviceName("  Ivy's iPad \n") == "Ivy's iPad")
    #expect(PairingLink.sanitizedDeviceName("") == "iPhone")
    #expect(PairingLink.sanitizedDeviceName("   \n") == "iPhone")
    #expect(PairingLink.sanitizedDeviceName("a\u{0007}b\u{200B}c\u{2028}d") == "abcd")
    #expect(PairingLink.sanitizedDeviceName("\u{E000}\u{0378}") == "iPhone")  // Co, Cn
    #expect(PairingLink.sanitizedDeviceName("👨\u{200D}👩\u{FE0F}") == "👨\u{200D}👩\u{FE0F}")
    // NFC: e + combining acute -> é (1 scalar)
    #expect(PairingLink.sanitizedDeviceName("e\u{0301}") == "\u{00E9}")
    let long = String(repeating: "x", count: 100)
    #expect(PairingLink.sanitizedDeviceName(long).unicodeScalars.count == 40)
    let emoji = String(repeating: "😀", count: 60)
    #expect(PairingLink.sanitizedDeviceName(emoji).unicodeScalars.count == 40)
  }

  @Test func hostMustBeInAllowlist() {
    let u = URL(string: "mwp://pair?code=ABC234&api=https%3A%2F%2Fevil.example.com")!
    #expect(PairingLink(url: u, allowedHosts: hosts, allowInsecureLocalhost: false) == nil)
    #expect(PairingLink(url: u, allowedHosts: [], allowInsecureLocalhost: false) == nil)
    #expect(
      PairingLink(url: u, allowedHosts: ["evil.example.com"], allowInsecureLocalhost: false) != nil)
    let upper = URL(string: "mwp://pair?code=ABC234&api=https%3A%2F%2FX.Example.COM")!
    #expect(PairingLink(url: upper, allowedHosts: hosts, allowInsecureLocalhost: false) != nil)
    #expect(
      PairingLink(
        code: "ABC234", apiBase: URL(string: "https://evil.example.com")!, allowedHosts: hosts)
        == nil)
    // a subdomain of an allowed host is not allowed
    #expect(
      PairingLink(
        code: "ABC234", apiBase: URL(string: "https://a.x.example.com")!, allowedHosts: hosts)
        == nil)
  }

  @Test func trailingDotHostIsRejected() {
    let u = URL(string: "mwp://pair?code=ABC234&api=https%3A%2F%2Fx.example.com.")!
    #expect(PairingLink(url: u, allowedHosts: hosts, allowInsecureLocalhost: false) == nil)
    #expect(
      PairingLink(
        code: "ABC234", apiBase: URL(string: "https://x.example.com./prod")!, allowedHosts: hosts)
        == nil)
  }

  @Test func loopbackNeedsToBeAllowedToo() {
    let u = URL(string: "mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1%3A8787")!
    #expect(PairingLink(url: u, allowedHosts: hosts, allowInsecureLocalhost: true) == nil)
    #expect(PairingLink(url: u, allowedHosts: ["127.0.0.1"], allowInsecureLocalhost: true) != nil)
  }

  @Test func policyReadsInfoPlistValues() {
    #expect(
      PairingPolicy.hosts(from: ["A.example.com", " b.example.com "]) == [
        "a.example.com", "b.example.com",
      ])
    #expect(
      PairingPolicy.hosts(from: "a.example.com  B.example.com") == [
        "a.example.com", "b.example.com",
      ])
    #expect(PairingPolicy.hosts(from: "$(MWP_ALLOWED_API_HOSTS)").isEmpty)
    #expect(PairingPolicy.hosts(from: nil).isEmpty)
    #expect(PairingPolicy.hosts(from: 5).isEmpty)
    #expect(PairingPolicy.fromInfoPlist(bundle: Bundle(for: BundleToken.self)).allowedHosts.isEmpty)
  }
}

private final class BundleToken {}

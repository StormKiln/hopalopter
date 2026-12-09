import Foundation
import Testing

@testable import MWPKit

@MainActor @Suite struct AddDeviceModelTests {
  let base = URL(string: "http://127.0.0.1:8787")!
  let t0 = Date(timeIntervalSince1970: 2_000_000)

  @Test func pairingURLPercentEncodesTheApiAndRoundTrips() throws {
    let url = AddDeviceModel.pairingURL(code: "ABC234", apiBase: base)
    #expect(url.absoluteString == "mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1%3A8787")
    let policy = PairingPolicy(allowedHosts: ["127.0.0.1"], allowInsecureLocalhost: true)
    let link = try #require(PairingLink(url: url, policy: policy))
    #expect(link.code == "ABC234")
    #expect(link.apiBase == base)

    let prod = URL(string: "https://api.example.com/prod")!
    let u2 = AddDeviceModel.pairingURL(code: "XYZ789", apiBase: prod)
    #expect(u2.absoluteString == "mwp://pair?code=XYZ789&api=https%3A%2F%2Fapi.example.com%2Fprod")
    #expect(
      PairingLink(url: u2, allowedHosts: ["api.example.com"], allowInsecureLocalhost: false)?
        .apiBase == prod)
  }

  @Test func makesACode() async {
    var calls = 0
    let expires = t0.addingTimeInterval(600)
    let model = AddDeviceModel(apiBase: base) {
      calls += 1
      return ("ABC234", expires)
    }
    #expect(model.state == .idle)
    await model.makeCode()
    #expect(calls == 1)
    #expect(
      model.state
        == .ready(
          code: "ABC234", expiresAt: expires,
          link: AddDeviceModel.pairingURL(code: "ABC234", apiBase: base)))
  }

  @Test func failuresShowCopy() async {
    let model = AddDeviceModel(apiBase: base) { throw SyncAPIError.retryable("offline") }
    await model.makeCode()
    #expect(model.state == .failed("Couldn't reach your family. Check the internet and try again."))
    let revoked = AddDeviceModel(apiBase: base) { throw SyncAPIError.unauthorized }
    await revoked.makeCode()
    #expect(revoked.state == .failed("This device was disconnected, so it can't add others."))
    let other = AddDeviceModel(apiBase: base) { throw SyncAPIError.badResponse("x") }
    await other.makeCode()
    #expect(other.state == .failed("Couldn't make a code. Try again."))
  }

  @Test func countdown() {
    let exp = t0.addingTimeInterval(600)
    #expect(AddDeviceModel.countdown(until: exp, now: t0) == "10:00")
    #expect(AddDeviceModel.countdown(until: exp, now: t0.addingTimeInterval(1)) == "9:59")
    #expect(AddDeviceModel.countdown(until: exp, now: t0.addingTimeInterval(599.2)) == "0:01")
    #expect(AddDeviceModel.countdown(until: exp, now: t0.addingTimeInterval(600)) == nil)
    #expect(AddDeviceModel.countdown(until: exp, now: t0.addingTimeInterval(900)) == nil)
  }

  @Test func countdownAccessibilityText() {
    let exp = t0.addingTimeInterval(600)
    #expect(
      AddDeviceModel.spokenCountdown(until: exp, now: t0.addingTimeInterval(1))
        == "Works for 10 more minutes")
    #expect(
      AddDeviceModel.spokenCountdown(until: exp, now: t0.addingTimeInterval(570))
        == "Works for 30 more seconds")
    #expect(
      AddDeviceModel.spokenCountdown(until: exp, now: t0.addingTimeInterval(540))
        == "Works for 1 more minute")
    #expect(
      AddDeviceModel.spokenCountdown(until: exp, now: t0.addingTimeInterval(600))
        == "This code has run out")
  }

  @Test func notPairedShowsFailureWithoutCallingTheServer() async {
    var calls = 0
    let model = AddDeviceModel(apiBase: nil) {
      calls += 1
      return ("ABC234", Date())
    }
    await model.makeCode()
    #expect(calls == 0)
    #expect(model.state == .failed("This device isn't connected to a family."))
  }
}

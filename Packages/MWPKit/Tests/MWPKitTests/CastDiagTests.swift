import Foundation
import Testing

@testable import MWPKit

@Suite struct CastDiagTests {
  // MARK: Redaction

  @Test func aUrlWithTheAudioKeyIsRemovedWithItsQuery() {
    let out = CastDiag.redact(
      "loading https://cdn.example.com/s/e1.m4a?k=SeCrEt123&x=1 now, then wss://10.0.0.7:8009/x")
    #expect(out == "loading <url> now, then <url>")
    #expect(!out.contains("SeCrEt123"))
    #expect(!out.contains("cdn.example.com"))
  }

  @Test func aBareQueryAndKeyValuesAreRemoved() {
    let out = CastDiag.redact("request path /s/e1.m4a?k=SeCrEt123 token: abcDEF key=zzz")
    #expect(!out.contains("SeCrEt123"))
    #expect(!out.contains("abcDEF"))
    #expect(!out.contains("zzz"))
  }

  @Test func ipAddressesAreRemoved() {
    let out = CastDiag.redact(
      "socket to 192.168.1.23:8009 failed, also fe80::1c2d:3e4f:5a6b:7c8d and 2001:db8::1")
    #expect(out == "socket to <ip> failed, also <ip> and <ip>")
  }

  @Test func aClockTimeIsNotTakenForAnIPv6Address() {
    #expect(CastDiag.redact("heartbeat at 12:34:56") == "heartbeat at 12:34:56")
  }

  @Test func knownDeviceNamesAreRemovedWhateverTheCase() {
    let out = CastDiag.redact(
      "device Living Room Speaker connected; LIVING ROOM SPEAKER resumed",
      knownNames: ["Living Room Speaker"])
    #expect(out == "device <speaker> connected; <speaker> resumed")
  }

  @Test func theLongerNameWinsOverAShorterOneInsideIt() {
    let out = CastDiag.redact(
      "device Kitchen Display resumed", knownNames: ["Kitchen", "Kitchen Display"])
    #expect(out == "device <speaker> resumed")
  }

  @Test func nameFieldsAreRemovedEvenWhenTheNameIsUnknown() {
    let a = CastDiag.redact(#"device {"friendlyName":"Ivy's Room","id":"x"}"#)
    #expect(!a.contains("Ivy"))
    let b = CastDiag.redact("device friendlyName=Theo Bedroom, status ok")
    #expect(!b.contains("Theo"))
    #expect(b.contains("status ok"))
  }

  @Test func hostsMacsIdsAndLongTokensAreRemoved() {
    let out = CastDiag.redact(
      "device Chromecast-ab12.local aa:bb:cc:dd:ee:ff 6f9619ff-8b86-d011-b42d-00c04fc964ff "
        + "0123456789abcdef0123456789abcdef AbCdEfGhIjKlMnOpQrStUv1234")
    #expect(out == "device <host> <mac> <id> <id> <token>")
  }

  @Test func filePathsAreRemoved() {
    let out = CastDiag.redact(
      "opened log file: /Users/someone/Library/Containers/x/cache/gck.log for device")
    #expect(out == "opened log file: <path> for device")
  }

  @Test func plainSessionTextSurvives() {
    let text = "session suspended, reason 2; heartbeat timeout after 10 s"
    #expect(CastDiag.redact(text) == text)
  }

  @Test func aLongMessageIsCapped() {
    let out = CastDiag.redact(String(repeating: "session ", count: 200))
    #expect(out.count <= CastDiag.maxSDKMessageLength + 1)
  }

  @Test func onlySessionAndConnectionMessagesAreRelayed() {
    #expect(CastDiag.isRelayable("Socket closed"))
    #expect(CastDiag.isRelayable("will RESUME the session"))
    #expect(CastDiag.isRelayable("device went away"))
    #expect(CastDiag.isRelayable("Heartbeat missed"))
    #expect(!CastDiag.isRelayable("Loaded 12 image assets"))
  }

  // MARK: Lines

  @Test func aLineStartsWithTheTagAndKeepsFieldsOnOneWordEach() {
    let line = CastDiag.line(
      "bg enter", [("model", "connected"), ("status", "a b"), ("age", "")])
    #expect(line == "cast-diag bg enter model=connected status=a_b age=none")
  }

  @Test func flagsAndDurationsAreFormatted() {
    #expect(CastDiag.flag(true) == "yes")
    #expect(CastDiag.flag(false) == "no")
    let now = Date(timeIntervalSince1970: 1000)
    #expect(CastDiag.seconds(since: nil, now: now) == "none")
    #expect(CastDiag.seconds(since: now.addingTimeInterval(-1199.6), now: now) == "1200")
    #expect(CastDiag.seconds(since: now.addingTimeInterval(5), now: now) == "0")
    #expect(CastDiag.seconds(Double.greatestFiniteMagnitude) == "none")
    #expect(CastDiag.seconds(29.7) == "30")
    #expect(CastDiag.seconds(-1) == "none")
    #expect(CastDiag.seconds(nil) == "none")
  }

  @Test func delaysAreWholeMilliseconds() {
    #expect(CastDiag.milliseconds(.milliseconds(1500)) == "1500")
    #expect(CastDiag.milliseconds(.seconds(8)) == "8000")
    #expect(CastDiag.milliseconds(.zero) == "0")
    #expect(CastDiag.milliseconds(.milliseconds(-5)) == "0")
  }

  @Test func theDelaySinceARemoteCommandIsOnlyGivenWhileItIsRecent() {
    CastDiag.noteRemoteCommandReceived()
    let soon = CastDiag.sinceRemoteCommand(now: .now + .milliseconds(250))
    #expect(Int(soon) ?? -1 >= 250)
    #expect(Int(soon) ?? Int.max < 1000)
    #expect(CastDiag.sinceRemoteCommand(now: .now + .seconds(31)) == "none")
  }

  @Test func errorFieldsKeepOnlyDomainsAndCodes() {
    let under = NSError(domain: NSPOSIXErrorDomain, code: 57)
    let error = NSError(
      domain: "example.cast", code: -2,
      userInfo: [
        NSUnderlyingErrorKey: under,
        NSLocalizedDescriptionKey: "Could not reach Kitchen at https://x.example/s?k=secret",
      ])
    let line = CastDiag.line("sdk didFailToStart", error.castDiagFields)
    #expect(
      line
        == "cast-diag sdk didFailToStart errDomain=example.cast errCode=-2 underDomain=NSPOSIXErrorDomain underCode=57"
    )
    #expect(!line.contains("secret"))
    #expect(!line.contains("Kitchen"))
  }

  @Test func theSpeakerHashIsShortStableAndHidesTheId() {
    let id = "6f9619ff8b86d011b42d00c04fc964ff"
    let hash = CastDiag.speakerHash(id)
    #expect(hash.count == 8)
    #expect(hash == CastDiag.speakerHash(id))
    #expect(hash != CastDiag.speakerHash(id + "0"))
    #expect(!id.contains(hash))
    #expect(CastDiag.speakerHash(nil) == "none")
    #expect(CastDiag.speakerHash("") == "none")
    // Pinned: the hash must not change between builds, or two runs could not be compared.
    #expect(CastDiag.speakerHash("abc") == "ba7816bf")
  }

  @Test func theStateNameHasNoSpeakerName() {
    #expect(CastSessionModel.State.connected(deviceName: "Kitchen").diagName == "connected")
    #expect(CastSessionModel.State.suspended(deviceName: "Kitchen").diagName == "suspended")
    #expect(CastSessionModel.State.idle.diagName == "idle")
  }

  // MARK: Switches

  @Test func bothSwitchesAreOffByDefault() throws {
    let defaults = try #require(UserDefaults(suiteName: "CastDiagTests.\(UUID().uuidString)"))
    #expect(CastDiagSwitches(defaults: defaults) == CastDiagSwitches())
    #expect(!CastDiagSwitches().sdkLogs)
    #expect(!CastDiagSwitches().suspendInBackground)
  }

  @Test func theSwitchesReadTheirOwnKeys() throws {
    let defaults = try #require(UserDefaults(suiteName: "CastDiagTests.\(UUID().uuidString)"))
    defaults.set(true, forKey: CastDiagSwitches.suspendInBackgroundKey)
    let only = CastDiagSwitches(defaults: defaults)
    #expect(only.suspendInBackground && !only.sdkLogs)
    defaults.set(true, forKey: CastDiagSwitches.sdkLogsKey)
    #expect(
      CastDiagSwitches(defaults: defaults)
        == CastDiagSwitches(sdkLogs: true, suspendInBackground: true))
  }

  @Test func aLaunchArgumentStyleStringValueTurnsASwitchOn() throws {
    // `-CastDiagSdkLogs YES` reaches UserDefaults as the string "YES".
    let defaults = try #require(UserDefaults(suiteName: "CastDiagTests.\(UUID().uuidString)"))
    defaults.set("YES", forKey: CastDiagSwitches.sdkLogsKey)
    #expect(CastDiagSwitches(defaults: defaults).sdkLogs)
  }
}

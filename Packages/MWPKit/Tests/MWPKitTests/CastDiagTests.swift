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

  // MARK: Messages shaped like the Cast SDK 4.8.6's own format strings (`strings` on the
  // framework), filled with identifying values. Nothing identifying may survive, whether or not
  // the app has learned the speaker's name.

  private static let identifying = [
    "Emma", "Bedroom", "Living Room", "Chromecast", "Moon Story", "Bedtime", "Toronto",
    "45.5", "73.5", "secret123", "zzzq", "7b2e9c1f", "Dad",
  ]

  private func expectNothingIdentifying(
    _ message: String, knownNames: [String] = [], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let out = CastDiag.redact(message, knownNames: knownNames)
    for word in Self.identifying {
      #expect(!out.contains(word), "\(word) survived in: \(out)", sourceLocation: sourceLocation)
    }
  }

  @Test func theSessionDescriptionKeepsNeitherTheSpeakerNorItsSessionId() {
    expectNothingIdentifying(
      "<0x600003f4: GCKCastSession; device = Emma’s Bedroom ('Living Room Chromecast'), "
        + "session ID = 7b2e9c1f-5a3d>")
  }

  @Test func aReceiverStatusTextThatNamesTheStoryIsRemoved() {
    expectNothingIdentifying("receiver status = 'Casting \"Moon Story\" for Emma’s Dad'")
    expectNothingIdentifying("device status = 'Moon Story'; session resumed")
  }

  @Test func anErrorKeepsItsDomainAndCodeButNotItsText() {
    let message =
      "session failed: Error Domain=com.google.cast.error Code=-5 "
      + "\"Couldn't connect to Emma’s Bedroom.\" UserInfo={NSLocalizedDescription=Couldn't "
      + "connect to Emma’s Bedroom., NSUnderlyingError=0x6000 {Error Domain=NSPOSIXErrorDomain "
      + "Code=57 \"Socket is not connected\"}}"
    expectNothingIdentifying(message)
    #expect(CastDiag.redact(message).contains("session failed"))
  }

  @Test func jsonObjectsAndKeysAreRemovedWhole() {
    expectNothingIdentifying(
      #"device update {"title":"Moon Story","artist":"Dad","albumName":"Bedtime","displayName":"Emma’s Bedroom"}"#
    )
    expectNothingIdentifying(
      #"device message "title": "Moon Story", "artist": "Dad", "albumName": "Bedtime""#)
    expectNothingIdentifying(#"session list [{"name":"Emma’s Bedroom"},{"name":"Den"}]"#)
  }

  @Test func locationFieldsAreRemoved() {
    expectNothingIdentifying(
      "device location latitude = 45.5, longitude = -73.5, timezone = America/Toronto, ok")
    #expect(
      CastDiag.redact("latitude: 45.5 longitude: -73.5 timeZone: America/Toronto")
        .contains("45.5") == false)
  }

  @Test func anyTopLevelDomainIsAHostAndItsPathGoesWithIt() {
    expectNothingIdentifying("socket to receiver-7b2e9c1f.zzzq:8009 closed")
    let out = CastDiag.redact("device fetched cdn.stories.zzzq/audio/Moon Story/e1.m4a done")
    #expect(!out.contains("zzzq"))
    #expect(!out.contains("audio"))
  }

  @Test func percentEncodedUrlsAndQueriesAreDecodedThenRemoved() {
    expectNothingIdentifying("session load https%3A%2F%2Fcdn.example.zzzq%2Fe1.m4a%3Fk%3Dsecret123")
    expectNothingIdentifying("session query %3Fk%3Dsecret123 sent")
    expectNothingIdentifying("session query %253Fk%253Dsecret123 sent")
  }

  @Test func quotedStringsAreRemovedWhateverTheyHold() {
    expectNothingIdentifying(
      #"device said "Emma’s Bedroom" and 'Living Room Chromecast' and “Dad”"#)
    expectNothingIdentifying("device (Emma's Bedroom) ('Living Room Chromecast')")
  }

  @Test func aNameIsMatchedOnWordBoundariesOnly() {
    let out = CastDiag.redact("device Den was Denied; den.", knownNames: ["Den"])
    #expect(out == "device <speaker> was Denied; <speaker>.")
    // The curly and the straight apostrophe are the same name.
    let names = ["Emma's Room"]
    #expect(
      CastDiag.redact("device Emma’s Room resumed", knownNames: names) == "device <speaker> resumed"
    )
  }

  @Test func encodedWhitespaceQuotesAndBracketsInAUrlDoNotEndItEarly() {
    for escape in ["%20", "%22", "%27", "%29", "%5D", "%3E", "%0A"] {
      expectNothingIdentifying(
        "session load https://cdn.example.zzzq/Moon\(escape)Story/e1.m4a?name=Emma\(escape)Dad"
          + "&k=secret123")
      expectNothingIdentifying(
        "session load https://cdn.example.zzzq/e1.m4a?title=Moon\(escape)Story%3Fk%3Dsecret123")
      expectNothingIdentifying(
        "session load https%3A%2F%2Fcdn.example.zzzq%2FMoon\(escape)Story%2Fe1.m4a"
          + "%3Fname%3DEmma\(escape)Dad%26k%3Dsecret123")
      let bare = CastDiag.redact("session query abc\(escape)def%3Fk%3Dsecret123 tail")
      #expect(!bare.contains("secret123"), "\(escape): \(bare)")
    }
  }

  @Test func severalEncodedRunsInOneWordAreAllRemoved() {
    let out = CastDiag.redact("session x%20y%3Fk%3Dsecret123%22z%3Fk%3Dsecret456 tail")
    #expect(out == "session <url> tail")
  }

  @Test func aQuotedIdWithSpacesIsRemovedWhole() {
    expectNothingIdentifying(#"device session ID = "7b2e9c1f Emma Dad" status ok "Moon Story""#)
    expectNothingIdentifying("device session ID = '7b2e9c1f Emma Dad' next 'Moon Story'")
    expectNothingIdentifying(#"device deviceId: "Emma’s Bedroom" and "Moon Story""#)
    expectNothingIdentifying(#"device "sessionId" : "7b2e9c1f Emma" , "Moon Story""#)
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

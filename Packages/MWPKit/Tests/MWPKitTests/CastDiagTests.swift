import Foundation
import Testing

@testable import MWPKit

/// The SDK log relay is an allowlist (`CastDiag.allowlisted`): these tests feed it every shape
/// that got through earlier, blacklist-style redaction, and check the OUTPUT as a property: it
/// holds only allowlisted words, small integers, error-domain constants, `…` and a few
/// punctuation marks, whatever the input held.
@Suite struct CastDiagTests {
  // MARK: The SDK log allowlist

  /// The characters an output may hold: letters, digits, `_` and `:` inside words, `…`, and
  /// `= , ; ( ) [ ] < >` with spaces. Never a quote, brace, slash, percent, dot or `@`.
  private static let allowedCharacters = CharacterSet.alphanumerics.union(
    CharacterSet(charactersIn: "_:…=,;()[]<> -."))

  /// Splits an output at its punctuation and spaces into the words it holds.
  private static func words(of output: String) -> [String] {
    output.split(whereSeparator: { " =,;()[]<>:".contains($0) }).map(String.init)
  }

  /// Every word of `output` is `…`, a small integer, a domain constant, or made of allowlisted
  /// vocabulary only.
  private func expectOnlyAllowlisted(
    _ output: String, input: String, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(
      output.unicodeScalars.allSatisfy { Self.allowedCharacters.contains($0) },
      "characters outside the allowed set in \(output) (from \(input))",
      sourceLocation: sourceLocation)
    for word in Self.words(of: output) {
      let ok =
        word == "…" || CastDiag.isSmallInteger(word) || CastDiag.errorDomains.contains(word)
        || CastDiag.isVocabulary(word)
      #expect(
        ok, "\(word) is not allowlisted, in \(output) (from \(input))",
        sourceLocation: sourceLocation)
    }
  }

  /// Messages of every shape that got through before, filled with names, titles, hosts with odd
  /// top-level domains, ids, keys and addresses.
  private static let hostile: [String] = [
    // The SDK's own format strings (`strings` on GoogleCast 4.8.6), filled in.
    "<0x600003f4: GCKCastSession; device = Emma’s Bedroom ('Living Room Chromecast'), session ID = 7b2e9c1f-5a3d>",
    "<0x6000: GCKCastChannel; sessionID = 7b2e9c1f, transportID = web-12, status = 'Casting \"Moon Story\" for Emma’s Dad'>",
    "session failed: Error Domain=com.google.cast.GCKError Code=-5 \"Couldn't connect to Emma’s Bedroom.\" UserInfo={NSLocalizedDescription=Couldn't connect to Emma’s Bedroom., NSUnderlyingError=0x6000 {Error Domain=NSPOSIXErrorDomain Code=57 \"Socket is not connected\"}, NSErrorFailingURLKey=https://cdn.example.zzzq/Moon%20Story/e1.m4a?k=secret123}",
    "UserInfo={reason=closed, url=https://cdn.example.zzzq/e1.m4a?k=secret123}",
    "UserInfo={NSErrorFailingURLStringKey=http://10.0.0.7:8009/x?k=secret123}",
    "channel 'urn:x-cast:com.google.cast.tp.heartbeat' did disconnect",
    "castSocket:didDisconnectWithError:Error Domain=NSPOSIXErrorDomain Code=57 to Emma’s Bedroom",
    "handleConnectionError error=Emma’s Bedroom device=<GCKDevice 0x1: Emma’s Bedroom, 192.168.1.23:8009>",
    "scheduleReconnect, self.reconnectTimeout = 5.000000, to device=Emma’s Bedroom",
    "[0x6000] joinApplication sessionID: 7b2e9c1f-5a3d-4e1f-9d2a-0123456789ab, joinOptions: {\"launchOptions\":\"x\"}",
    "device {\"title\":\"Moon Story\",\"artist\":\"Dad\",\"albumName\":\"Bedtime\",\"displayName\":\"Emma’s Bedroom\"}",
    "device message \"title\": \"Moon Story\", \"artist\": \"Dad\", \"albumName\": \"Bedtime\"",
    "session list [{\"name\":\"Emma’s Bedroom\"},{\"name\":\"Den\"}]",
    "device location latitude = 45.5, longitude = -73.5, timezone = America/Toronto, ok",
    // Hosts, addresses, percent-encoding.
    "socket to receiver-7b2e9c1f.zzzq:8009 closed",
    "device fetched cdn.stories.zzzq/audio/Moon Story/e1.m4a done",
    "socket 192.168.1.23:8009 fe80::1c2d:3e4f:5a6b:7c8d 2001:db8::1 aa:bb:cc:dd:ee:ff at 12:34:56",
    "session load https%3A%2F%2Fcdn.example.zzzq%2Fe1.m4a%3Fk%3Dsecret123",
    "session query %3Fk%3Dsecret123 sent",
    "session query %253Fk%253Dsecret123 sent",
    "session x%20y%3Fk%3Dsecret123%22z%3Fk%3Dsecret456 tail",
    "{\"url\":\"https://cdn.example.zzzq/Moon%20Story?name=Emma%22Dad&k=secret123\",\"id\":\"device\"}",
    "{\"a\":\"x%20y\",\"k\":\"secret123\"} session ok",
    // Quotes, apostrophes, ids.
    "device said \"Emma’s Bedroom\" and 'Living Room Chromecast' and “Dad”",
    "device (Emma's Bedroom) ('Living Room Chromecast')",
    "device session ID = \"7b2e9c1f Emma Dad\" status ok \"Moon Story\"",
    "device session ID = '7b2e9c1f Emma Dad' next 'Moon Story'",
    "device session ID = \"7b2e9c1f Emma Dad next 'Moon Story' unterminated",
    "device sessionID = Emma's Bedroom's id and 'Moon Story'",
    "device deviceId: \"Emma’s Bedroom\" and \"Moon Story\"",
    "device \"sessionId\" : \"7b2e9c1f Emma\" , \"Moon Story\"",
    // The reviewer's R1-R4.
    "Cannot connect to 'Emma’s Bedroom' because the socket closed",
    "device 'Theo’s Room' - session resumed",
    "friendlyName = Emma, the Kids room",
    "friendlyName = Kids; upstairs",
    "rawID = 'Emma's Room', ok",
    "id = \"Emma \\\"Kids\\\" Room\"",
    "device renamed to Theo’s Room",
    "network Smith Family WiFi",
    // Odd inputs.
    "", "   ", "%", "\"", "'", "{", "…", "session\u{0}device", "séssion dévice 会话 設備",
    String(repeating: "session ", count: 200),
  ]

  @Test func everyShapeThatGotThroughBeforeLeavesOnlyAllowlistedOutput() {
    for input in Self.hostile {
      expectOnlyAllowlisted(CastDiag.allowlisted(input), input: input)
    }
  }

  @Test func theOutputHoldsNoFragmentOfWhatIdentifies() {
    // The property above, plus a direct look at the words that matter most.
    let identifying = [
      "Emma", "Bedroom", "Living", "Chromecast", "Moon", "Story", "Bedtime", "Toronto", "45.5",
      "73.5", "secret", "zzzq", "7b2e9c1f", "Dad", "Kids", "Theo", "Smith", "WiFi", "Den",
      "example", "192", "10.0", "fe80", "db8",
    ]
    for input in Self.hostile {
      let out = CastDiag.allowlisted(input)
      for word in identifying {
        #expect(!out.contains(word), "\(word) survived in \(out) (from \(input))")
      }
    }
  }

  @Test func sdkVocabularyAndNumbersAreKept() {
    #expect(
      CastDiag.allowlisted("session suspended, reason 2; heartbeat timeout after 10 s")
        == "session suspended, reason 2; heartbeat timeout after 10 …")
    #expect(CastDiag.allowlisted("Socket closed") == "Socket closed")
    #expect(
      CastDiag.allowlisted("-[GCKCastDeviceConnector heartbeatChannelDidTimeout:]")
        == "[GCKCastDeviceConnector heartbeatChannelDidTimeout:]")
    #expect(
      CastDiag.allowlisted("castSocket:didDisconnectWithError:")
        == "castSocket:didDisconnectWithError:")
  }

  @Test func anErrorKeepsItsDomainAndCodeButNotItsText() {
    let message =
      "session failed: Error Domain=com.google.cast.GCKError Code=-5 "
      + "\"Couldn't connect to Emma’s Bedroom.\" UserInfo={NSLocalizedDescription=Couldn't "
      + "connect to Emma’s Bedroom., NSUnderlyingError=0x6000 {Error Domain=NSPOSIXErrorDomain "
      + "Code=57 \"Socket is not connected\"}}"
    let out = CastDiag.allowlisted(message)
    #expect(out.contains("session failed"))
    #expect(out.contains("com.google.cast.GCKError"))
    #expect(out.contains("Code=-5"))
    #expect(!out.contains("Emma"))
    let underlying = CastDiag.allowlisted("Error Domain=NSPOSIXErrorDomain Code=57")
    #expect(underlying == "Error Domain=NSPOSIXErrorDomain Code=57")
    #expect(CastDiag.allowlisted("domain NSURLErrorDomain code -1009").contains("NSURLErrorDomain"))
  }

  @Test func numbersAreSmallIntegersOnly() {
    #expect(CastDiag.allowlisted("code 57, 123456, 1234567") == "code 57, 123456, …")
    #expect(CastDiag.allowlisted("code=-5") == "code=-5")
    #expect(CastDiag.allowlisted("45.5") == "…")
    #expect(CastDiag.allowlisted("10.0.0.1") == "…")
    #expect(CastDiag.allowlisted("12:34:56") == "…")
  }

  @Test func aLongMessageIsCapped() {
    let out = CastDiag.allowlisted(String(repeating: "session ", count: 200))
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

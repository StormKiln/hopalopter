import Foundation
import Testing

@testable import MWPKit

@MainActor @Suite struct PairingFlowTests {
  static let policy = PairingPolicy(
    allowedHosts: ["api.example.com", "127.0.0.1"], allowInsecureLocalhost: true)
  static let link = "mwp://pair?code=abc234&api=https%3A%2F%2Fapi.example.com%2Fprod"
  static let base = URL(string: "https://api.example.com/prod")!

  /// Records what the flow asked the app to do.
  final class Recorder {
    var calls: [(code: String, base: URL, name: String, replacing: Bool)] = []
    var remembered: [URL] = []
    var error: (any Error)?
  }

  private func makeFlow(
    paired: Bool = false, pairedBase: URL? = nil, sessionBase: URL? = nil,
    recorder: Recorder = Recorder()
  ) -> PairingFlow {
    PairingFlow(
      policy: Self.policy, deviceName: "Ivy's\u{0007} iPad ",
      sessionApiBase: { sessionBase ?? recorder.remembered.last },
      pairedApiBase: { paired ? (pairedBase ?? Self.base) : nil },
      rememberApiBase: { recorder.remembered.append($0) },
      pair: { link, name, replacing in
        recorder.calls.append((link.code, link.apiBase, name, replacing))
        if let e = recorder.error { throw e }
      })
  }

  @Test func startsAtEntryWithSanitisedName() {
    let flow = makeFlow()
    #expect(flow.step == .entry)
    #expect(flow.deviceName == "Ivy's iPad")
  }

  @Test func openingALinkConfirmsAndNeverPairsByItself() async {
    let r = Recorder()
    let flow = makeFlow(recorder: r)
    #expect(flow.open(URL(string: Self.link)!))
    guard case .confirm(let link) = flow.step else {
      Issue.record("expected confirm, got \(flow.step)")
      return
    }
    #expect(link.code == "ABC234")
    #expect(flow.confirmTitle == "Join the family at api.example.com?")
    #expect(flow.replaceWarning == nil)
    #expect(r.calls.isEmpty)
    #expect(r.remembered == [Self.base])
  }

  @Test func confirmTitleShowsPortWhenThereIsOne() {
    let flow = makeFlow()
    #expect(flow.open(URL(string: "mwp://pair?code=ABC234&api=http%3A%2F%2F127.0.0.1%3A8787")!))
    #expect(flow.confirmTitle == "Join the family at 127.0.0.1:8787?")
  }

  @Test func rejectsLinksOutsideThePolicy() {
    let flow = makeFlow()
    #expect(!flow.open(URL(string: "mwp://pair?code=ABC234&api=https%3A%2F%2Fevil.example.com")!))
    #expect(flow.step == .entry)
    #expect(flow.entryError == PairingFlow.badLinkText)
  }

  @Test func pasteAcceptsALinkWithSurroundingSpace() {
    let flow = makeFlow()
    #expect(flow.paste("  \(Self.link)\n"))
    #expect(
      flow.step == .confirm(PairingLink(code: "ABC234", apiBase: Self.base, policy: Self.policy)!))
    #expect(!flow.paste("hello"))
    #expect(flow.entryError == PairingFlow.badLinkText)
  }

  @Test func typedCodeNeedsAKnownHost() {
    let flow = makeFlow()
    #expect(!flow.canTypeCode)
    #expect(!flow.typeCode("ABC234"))
    #expect(flow.entryError == PairingFlow.needsHostText)
  }

  @Test func typedCodeUsesTheLastScannedHostThisSession() {
    let r = Recorder()
    let flow = makeFlow(recorder: r)
    _ = flow.open(URL(string: Self.link)!)
    flow.cancel()
    #expect(flow.canTypeCode)
    #expect(flow.typeCode(" xyz789 "))
    #expect(
      flow.step == .confirm(PairingLink(code: "XYZ789", apiBase: Self.base, policy: Self.policy)!))
  }

  @Test func typedCodeUsesThePairedHost() {
    let paired = URL(string: "http://127.0.0.1:8787")!
    let flow = makeFlow(paired: true, pairedBase: paired)
    #expect(flow.typeCode("XYZ789"))
    guard case .confirm(let link) = flow.step else {
      Issue.record("expected confirm")
      return
    }
    #expect(link.apiBase == paired)
  }

  @Test func typedCodeRejectsBadCodes() {
    let flow = makeFlow(paired: true)
    #expect(!flow.typeCode("ABC"))
    #expect(flow.entryError == PairingFlow.badCodeText)
  }

  @Test func joinPairsWithTheSanitisedName() async {
    let r = Recorder()
    let flow = makeFlow(recorder: r)
    _ = flow.open(URL(string: Self.link)!)
    flow.deviceName = "  Kitchen\u{200B} iPad\n"
    await flow.join()
    #expect(flow.step == .done)
    #expect(r.calls.count == 1)
    #expect(r.calls.first?.name == "Kitchen iPad")
    #expect(r.calls.first?.replacing == false)
  }

  @Test func alreadyPairedWarnsAndReplaces() async {
    let r = Recorder()
    let flow = makeFlow(paired: true, recorder: r)
    _ = flow.open(URL(string: Self.link)!)
    #expect(flow.replaceWarning == PairingFlow.replaceText)
    await flow.join()
    #expect(r.calls.first?.replacing == true)
  }

  @Test func joinOnlyFromConfirm() async {
    let r = Recorder()
    let flow = makeFlow(recorder: r)
    await flow.join()
    #expect(r.calls.isEmpty)
    #expect(flow.step == .entry)
  }

  @Test func failuresMapToCopyAndCanBeRetried() async {
    let r = Recorder()
    r.error = SyncAPIError.invalidCode
    let flow = makeFlow(recorder: r)
    _ = flow.open(URL(string: Self.link)!)
    await flow.join()
    guard case .failed(let link, let failure) = flow.step else {
      Issue.record("expected failed, got \(flow.step)")
      return
    }
    #expect(failure == .invalidCode)
    #expect(failure.message == "That code didn't work. Ask for a new code on a connected phone.")
    flow.retry()
    #expect(flow.step == .confirm(link))
    flow.cancel()
    #expect(flow.step == .entry)
  }

  @Test func errorCopy() {
    #expect(PairingFailure(SyncAPIError.invalidCode) == .invalidCode)
    #expect(PairingFailure(SyncAPIError.rateLimited) == .rateLimited)
    #expect(PairingFailure(SyncAPIError.retryable("offline")) == .network)
    #expect(PairingFailure(SyncAPIError.retryable("http_503")) == .network)
    #expect(PairingFailure(SyncEngineError.credentialsUnavailable) == .locked)
    #expect(PairingFailure(SyncEngineError.pairingInProgress) == .busy)
    #expect(PairingFailure(SyncAPIError.badResponse("redeem_shape")) == .other)
    #expect(PairingFailure(SyncCredentialsStoreError.writeFailed) == .other)
    #expect(PairingFailure.rateLimited.message == "Too many tries. Wait a few minutes.")
    #expect(
      PairingFailure.network.message
        == "Couldn't reach your family. Check the internet and try again.")
    for f in [PairingFailure.locked, .busy, .other] { #expect(!f.message.isEmpty) }
  }

  @Test func pairingStepIsShownWhileJoining() async {
    var seen: PairingFlow.Step?
    var flowRef: PairingFlow?
    let flow = PairingFlow(
      policy: Self.policy, deviceName: "iPad", sessionApiBase: { nil }, pairedApiBase: { nil },
      rememberApiBase: { _ in },
      pair: { _, _, _ in seen = flowRef?.step })
    flowRef = flow
    _ = flow.open(URL(string: Self.link)!)
    await flow.join()
    guard case .pairing = seen else {
      Issue.record("expected pairing while the call runs, got \(String(describing: seen))")
      return
    }
  }

  @Test func revokedDeviceGetsReconnectCopyAndReplaces() async {
    let r = Recorder()
    let flow = PairingFlow(
      policy: Self.policy, deviceName: "iPad", sessionApiBase: { nil },
      pairedApiBase: { Self.base }, isDisconnected: { true }, rememberApiBase: { _ in },
      pair: { link, name, replacing in r.calls.append((link.code, link.apiBase, name, replacing)) })
    _ = flow.open(URL(string: Self.link)!)
    #expect(flow.replaceWarning == "Reconnect this device to your family.")
    await flow.join()
    #expect(r.calls.first?.replacing == true)
  }

  @Test func startJoinKeepsOneTaskThatOutlivesTheCaller() async {
    let r = Recorder()
    let flow = makeFlow(recorder: r)
    _ = flow.open(URL(string: Self.link)!)
    let first = flow.startJoin()
    let second = flow.startJoin()
    await first.value
    await second.value
    #expect(r.calls.count == 1)
    #expect(flow.step == .done)
  }
}

@Suite struct PairingGateTests {
  @Test func onlyANeverPairedDeviceSkipsTheGrownUpCheck() {
    #expect(PairingGate.mayOpenWithoutGrownUpCheck(.notPaired))
    // Disconnected from a family: its data is still here.
    #expect(!PairingGate.mayOpenWithoutGrownUpCheck(.notPaired, owner: "fam"))
    #expect(!PairingGate.mayOpenWithoutGrownUpCheck(.unavailable))
    let c = SyncCredentials(
      apiBase: URL(string: "https://api.example.com")!, familyId: "f", deviceId: "d",
      token: "t", cdnBase: URL(string: "https://cdn.example.com")!, audioKey: "k", cursor: 0,
      lastSyncedAt: nil)
    #expect(!PairingGate.mayOpenWithoutGrownUpCheck(.paired(c)))
  }

  // MARK: Local listeners joining

  @Test func joiningListenersTextNamesEveryone() {
    #expect(PairingFlow.joiningListenersText([]) == nil)
    #expect(PairingFlow.joiningListenersText(["Ivy"]) == "Ivy on this device will join the family.")
    #expect(
      PairingFlow.joiningListenersText(["Ivy", "Theo"])
        == "Ivy and Theo on this device will join the family.")
    #expect(
      PairingFlow.joiningListenersText(["Ivy", "Theo", "Max"])
        == "Ivy, Theo and Max on this device will join the family.")
  }

  @MainActor @Test func confirmationListsLocalListenersOnANeverPairedDevice() {
    let flow = PairingFlow(
      policy: PairingFlowTests.policy, deviceName: "x", sessionApiBase: { nil },
      pairedApiBase: { nil },
      localListenerNames: { ["Ivy", "Theo"] }, rememberApiBase: { _ in },
      pair: { _, _, _ in })
    #expect(flow.joiningListeners == nil)  // nothing to confirm yet
    #expect(flow.open(URL(string: PairingFlowTests.link)!))
    #expect(flow.joiningListeners == "Ivy and Theo on this device will join the family.")
  }

  @MainActor @Test func confirmationListsNoListenersWhenThereAreNone() {
    let flow = PairingFlow(
      policy: PairingFlowTests.policy, deviceName: "x", sessionApiBase: { nil },
      pairedApiBase: { nil },
      localListenerNames: { [] }, rememberApiBase: { _ in }, pair: { _, _, _ in })
    #expect(flow.open(URL(string: PairingFlowTests.link)!))
    #expect(flow.joiningListeners == nil)
  }

  /// A paired device's listeners are already the current family's; the replace warning covers it.
  @MainActor @Test func confirmationOmitsListenersWhenReplacingAFamily() {
    let flow = PairingFlow(
      policy: PairingFlowTests.policy, deviceName: "x", sessionApiBase: { nil },
      pairedApiBase: { PairingFlowTests.base }, localListenerNames: { ["Ivy"] },
      rememberApiBase: { _ in },
      pair: { _, _, _ in })
    #expect(flow.open(URL(string: PairingFlowTests.link)!))
    #expect(flow.joiningListeners == nil)
  }
}

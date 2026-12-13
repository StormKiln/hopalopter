import Foundation

/// Why joining a family failed, as the person sees it.
public enum PairingFailure: Equatable, Sendable {
  /// The code was wrong, expired or already used (including a lost response that burned it).
  case invalidCode
  case rateLimited
  case network
  /// The Keychain could not be read.
  case locked
  case busy
  case other

  public init(_ error: any Error) {
    switch error {
    case SyncAPIError.invalidCode: self = .invalidCode
    case SyncAPIError.rateLimited: self = .rateLimited
    case SyncAPIError.retryable: self = .network
    case SyncEngineError.credentialsUnavailable: self = .locked
    case SyncEngineError.pairingInProgress: self = .busy
    default: self = .other
    }
  }

  public var message: String {
    switch self {
    case .invalidCode: "That code didn't work. Ask for a new code on a connected phone."
    case .rateLimited: "Too many tries. Wait a few minutes."
    case .network: "Couldn't reach your family. Check the internet and try again."
    case .locked: "Unlock this device and try again."
    case .busy: "This device is already joining. Wait a moment."
    case .other: "Something went wrong. Ask for a new code on a connected phone."
    }
  }
}

/// "Connect this device": a link or code is scanned, pasted or typed, the person confirms the
/// family's host and this device's name, then the app pairs. A link never pairs by itself.
///
/// Steps: `entry` → `confirm(link)` → `pairing(link)` → `done` or `failed(link, failure)`.
@MainActor @Observable public final class PairingFlow {
  public enum Step: Equatable, Sendable {
    case entry
    case confirm(PairingLink)
    case pairing(PairingLink)
    case done
    case failed(PairingLink, PairingFailure)
  }

  public static let badLinkText =
    "That link didn't work. Scan the code again or paste the whole link."
  public static let badCodeText = "Codes are 6 letters and numbers, like ABC234."
  // TODO(#134): with the single-host fallback a fresh device can type a bare code, and this goes.
  public static let needsHostText =
    "Scan the code or paste the link first, so this device knows where your family is."
  public static let reconnectText = "Reconnect this device to your family."
  /// Said before joining when this device holds a family's data. We cannot tell whether the code
  /// is for the same family until it is used, so it says what happens in both cases.
  public static let switchConfirmationText =
    "If this code is for a different family, the listeners, places and favourites on this "
    + "device are removed first, and anything not yet shared with the old family is lost. "
    + "Downloads stay. If it is the same family, nothing is removed."
  public static let replaceText =
    "This device is connected to a family. " + switchConfirmationText

  public private(set) var step: Step = .entry
  /// Shown under the entry options after a link or code was refused.
  public private(set) var entryError: String?
  /// This device's name as the family will see it (sanitised again on Join).
  public var deviceName: String

  @ObservationIgnored private let policy: PairingPolicy
  @ObservationIgnored private let sessionApiBase: @MainActor () -> URL?
  @ObservationIgnored private let pairedApiBase: @MainActor () -> URL?
  @ObservationIgnored private let isDisconnected: @MainActor () -> Bool
  @ObservationIgnored private let localListenerNames: @MainActor () -> [String]
  @ObservationIgnored private let holdsFamilyData: @MainActor () -> Bool
  @ObservationIgnored private var joinTask: Task<Void, Never>?
  @ObservationIgnored private let rememberApiBase: @MainActor (URL) -> Void
  @ObservationIgnored private let pair:
    @MainActor (PairingLink, String, _ replacing: Bool) async throws -> Void

  /// - Parameters:
  ///   - sessionApiBase: the API of the last link scanned or pasted in this app session.
  ///   - pairedApiBase: the current family's API when this device is paired, else nil.
  ///   - isDisconnected: the server revoked this device (`SyncStatus.disconnected`).
  ///   - localListenerNames: this device's listeners, in order (they join the family as they
  ///     are, alongside any of the family's own listeners with the same names).
  ///   - holdsFamilyData: this device holds a family's data (it is paired, or was and still has
  ///     that family's listeners): joining needs the grown-up's confirmation, because a different
  ///     family clears it.
  ///   - rememberApiBase: records an accepted link's API for `sessionApiBase`.
  ///   - pair: quiesces the app and pairs (`SyncEngine.pair`).
  public init(
    policy: PairingPolicy, deviceName: String,
    sessionApiBase: @escaping @MainActor () -> URL?,
    pairedApiBase: @escaping @MainActor () -> URL?,
    isDisconnected: @escaping @MainActor () -> Bool = { false },
    localListenerNames: @escaping @MainActor () -> [String] = { [] },
    holdsFamilyData: @escaping @MainActor () -> Bool = { false },
    rememberApiBase: @escaping @MainActor (URL) -> Void,
    pair: @escaping @MainActor (PairingLink, String, _ replacing: Bool) async throws -> Void
  ) {
    self.policy = policy
    self.deviceName = PairingLink.sanitizedDeviceName(deviceName)
    self.sessionApiBase = sessionApiBase
    self.pairedApiBase = pairedApiBase
    self.isDisconnected = isDisconnected
    self.localListenerNames = localListenerNames
    self.holdsFamilyData = holdsFamilyData
    self.rememberApiBase = rememberApiBase
    self.pair = pair
  }

  // MARK: Entry

  /// A scanned or opened `mwp://pair` link. Shows the confirmation; never pairs.
  @discardableResult public func open(_ url: URL) -> Bool {
    guard canEnter else { return false }
    guard let link = PairingLink(url: url, policy: policy) else {
      entryError = Self.badLinkText
      return false
    }
    rememberApiBase(link.apiBase)
    show(link)
    return true
  }

  @discardableResult public func paste(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed), url.scheme != nil else {
      entryError = Self.badLinkText
      return false
    }
    return open(url)
  }

  /// The API a typed code goes to: the last scanned or pasted link's, else the paired family's.
  public var typedCodeApiBase: URL? { sessionApiBase() ?? pairedApiBase() }
  public var canTypeCode: Bool { typedCodeApiBase != nil }

  @discardableResult public func typeCode(_ code: String) -> Bool {
    guard canEnter else { return false }
    guard let base = typedCodeApiBase else {
      entryError = Self.needsHostText
      return false
    }
    guard let link = PairingLink(code: code, apiBase: base, policy: policy) else {
      entryError = Self.badCodeText
      return false
    }
    show(link)
    return true
  }

  /// A new link or code may replace the one on screen, but not while joining or once joined.
  private var canEnter: Bool {
    switch step {
    case .pairing, .done: false
    case .entry, .confirm, .failed: true
    }
  }

  private func show(_ link: PairingLink) {
    entryError = nil
    switchConfirmed = false
    step = .confirm(link)
  }

  // MARK: Confirm

  /// The link being confirmed (or joined, or that failed).
  public var link: PairingLink? {
    switch step {
    case .confirm(let l), .pairing(let l), .failed(let l, _): l
    case .entry, .done: nil
    }
  }

  /// Host (and port, if any) exactly as it will be contacted.
  public static func displayHost(_ url: URL) -> String {
    let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
    var host = c?.host ?? url.absoluteString
    if host.contains(":") { host = "[\(host)]" }  // IPv6
    if let port = c?.port { host += ":\(port)" }
    return host
  }

  public var confirmTitle: String {
    guard let link else { return "" }
    return "Join the family at \(Self.displayHost(link.apiBase))?"
  }

  /// Joining must be confirmed first: this device holds a family's data, and a different family
  /// clears it (`SyncEngine.pair`).
  public var needsSwitchConfirmation: Bool { holdsFamilyData() }
  public var switchConfirmationMessage: String { Self.switchConfirmationText }
  /// The warning to show on the confirmation beyond `replaceWarning`, which already says it for a
  /// connected device: a device that was disconnected here, or revoked, still holds the data.
  public var switchWarning: String? {
    needsSwitchConfirmation && replaceWarning != Self.replaceText
      ? Self.switchConfirmationText : nil
  }
  @ObservationIgnored private var switchConfirmed = false

  /// The grown-up has read `switchConfirmationMessage` and agreed, for the link on screen.
  public func confirmSwitch() { switchConfirmed = true }

  public var isAlreadyPaired: Bool { pairedApiBase() != nil }

  /// Shown on the confirmation when joining would replace this device's family.
  /// A revoked device is reconnecting rather than switching families.
  public var replaceWarning: String? {
    if isDisconnected() { return Self.reconnectText }
    return isAlreadyPaired ? Self.replaceText : nil
  }

  /// On the confirmation of a never-paired device with listeners: who will join the family
  /// ("Ivy and Theo on this device will join the family."), so nobody is surprised to find two
  /// Ivys. Nil otherwise (a paired device's listeners already belong to its family, and one that
  /// was in a family and was disconnected holds that family's listeners, which a different family
  /// clears rather than takes in).
  public var joiningListeners: String? {
    guard link != nil, !isAlreadyPaired, !holdsFamilyData() else { return nil }
    return Self.joiningListenersText(localListenerNames())
  }

  nonisolated public static func joiningListenersText(_ names: [String]) -> String? {
    guard let last = names.last else { return nil }
    let who =
      names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    return "\(who) on this device will join the family."
  }

  /// Starts `join()` in a task the flow keeps, so it is not cancelled with the view that asked
  /// (a pairing cut off half way would need a new code). Repeated calls share one task.
  @discardableResult public func startJoin() -> Task<Void, Never> {
    if let joinTask { return joinTask }
    let task = Task { [weak self] in
      await self?.join()
      self?.joinTask = nil
    }
    joinTask = task
    return task
  }

  /// Join: only from the confirmation.
  public func join() async {
    guard case .confirm(let link) = step else { return }
    guard switchConfirmed || !needsSwitchConfirmation else { return }
    let name = PairingLink.sanitizedDeviceName(deviceName)
    deviceName = name
    let replacing = isAlreadyPaired
    step = .pairing(link)
    do {
      try await pair(link, name, replacing)
      step = .done
    } catch {
      step = .failed(link, PairingFailure(error))
    }
  }

  /// Back to the confirmation after a failure (same link).
  public func retry() {
    guard case .failed(let link, _) = step else { return }
    switchConfirmed = false
    step = .confirm(link)
  }

  /// Back to scanning / pasting / typing.
  public func cancel() {
    if case .pairing = step { return }
    step = .entry
  }
}

/// Where a pairing link may open without the grown-up check.
public enum PairingGate {
  /// Only on a device that has never been in a family: there is none on it to protect yet. A
  /// paired device, one that was and still holds that family's data (`owner`: the family it
  /// belonged to, kept after Disconnect), or one whose Keychain can't be read, keeps the link
  /// waiting for the grown-up check.
  public static func mayOpenWithoutGrownUpCheck(
    _ credentials: SyncCredentialsLoad, owner: String? = nil
  ) -> Bool {
    credentials == .notPaired && owner == nil
  }
}

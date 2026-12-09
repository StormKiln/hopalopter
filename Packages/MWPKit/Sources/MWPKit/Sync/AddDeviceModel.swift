import Foundation

/// "Add a device": asks the server for a one-time code (`SyncAPI.createPairingCode`) and builds
/// the `mwp://pair` link the new device scans. `apiBase` is nil when this device isn't paired.
@MainActor @Observable public final class AddDeviceModel {
  public enum State: Equatable, Sendable {
    case idle
    case loading
    case ready(code: String, expiresAt: Date, link: URL)
    case failed(String)
  }

  public private(set) var state: State = .idle

  @ObservationIgnored private let apiBase: URL?
  @ObservationIgnored private let create:
    @MainActor () async throws -> (
      code: String, expiresAt: Date
    )

  public init(
    apiBase: URL?,
    create: @escaping @MainActor () async throws -> (code: String, expiresAt: Date)
  ) {
    self.apiBase = apiBase
    self.create = create
  }

  /// Makes a new code (ignored while one is being made).
  public func makeCode() async {
    if case .loading = state { return }
    guard let apiBase else {
      state = .failed(Self.notConnectedText)
      return
    }
    state = .loading
    do {
      let (code, expiresAt) = try await create()
      state = .ready(
        code: code, expiresAt: expiresAt, link: Self.pairingURL(code: code, apiBase: apiBase))
    } catch {
      state = .failed(Self.message(for: error))
    }
  }

  public static let notConnectedText = "This device isn't connected to a family."

  static func message(for error: any Error) -> String {
    switch error {
    case SyncAPIError.unauthorized: "This device was disconnected, so it can't add others."
    case SyncAPIError.retryable: PairingFailure.network.message
    case SyncAPIError.rateLimited: PairingFailure.rateLimited.message
    default: "Couldn't make a code. Try again."
    }
  }

  /// `mwp://pair?code=CODE&api=<apiBase, fully percent-encoded>`.
  public static func pairingURL(code: String, apiBase: URL) -> URL {
    var allowed = CharacterSet.alphanumerics.intersection(.init(charactersIn: "\u{0}"..."\u{7F}"))
    allowed.insert(charactersIn: "-._~")
    let api = apiBase.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    let c = code.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    return URL(string: "mwp://pair?code=\(c)&api=\(api)")!
  }

  private static func remaining(until: Date, now: Date) -> Int {
    Int(until.timeIntervalSince(now).rounded(.up))
  }

  /// "9:59"; nil once the code has run out.
  public static func countdown(until: Date, now: Date) -> String? {
    let secs = remaining(until: until, now: now)
    guard secs > 0 else { return nil }
    return String(format: "%d:%02d", secs / 60, secs % 60)
  }

  /// The countdown for VoiceOver, in words.
  public static func spokenCountdown(until: Date, now: Date) -> String {
    let secs = remaining(until: until, now: now)
    guard secs > 0 else { return "This code has run out" }
    if secs < 60 { return secs == 1 ? "Works for 1 more second" : "Works for \(secs) more seconds" }
    let mins = (secs + 59) / 60
    return mins == 1 ? "Works for 1 more minute" : "Works for \(mins) more minutes"
  }
}

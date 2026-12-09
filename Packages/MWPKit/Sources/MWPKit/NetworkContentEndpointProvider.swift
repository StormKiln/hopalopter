import Foundation

/// The CDN and audio key issued by pairing (read from the stored credentials). Nil when the
/// device is not paired. While the Keychain is unreadable the last known endpoint is kept.
public final class NetworkContentEndpointProvider: ContentEndpointProvider, @unchecked Sendable {
  private let credentials: any SyncCredentialsStoring
  private let lock = NSLock()
  private var cached: ContentEndpoint?

  public init(credentials: any SyncCredentialsStoring) { self.credentials = credentials }

  public func current() async -> ContentEndpoint? {
    switch credentials.load() {
    case .paired(let c):
      let endpoint = ContentEndpoint(cdnBase: c.cdnBase, audioKey: c.audioKey)
      lock.withLock { cached = endpoint }
      return endpoint
    case .notPaired:
      lock.withLock { cached = nil }
      return nil
    case .unavailable:
      return lock.withLock { cached }
    }
  }

  /// `SyncEngine.onAudioKeyChanged`: use the new endpoint without waiting for a Keychain read.
  public func didChange(endpoint: ContentEndpoint) { lock.withLock { cached = endpoint } }
}

/// Asks each provider in order and returns the first endpoint found.
public struct CompositeContentEndpointProvider: ContentEndpointProvider {
  private let providers: [any ContentEndpointProvider]

  public init(_ providers: [any ContentEndpointProvider]) { self.providers = providers }

  public func current() async -> ContentEndpoint? {
    for provider in providers {
      if let endpoint = await provider.current() { return endpoint }
    }
    return nil
  }
}

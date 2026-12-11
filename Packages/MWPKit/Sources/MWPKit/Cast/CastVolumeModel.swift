import Foundation
import Observation

/// What a Cast receiver says about its volume control (`GCKSessionTraits`).
public struct CastVolumeTraits: Sendable, Equatable {
  public var minimum: Float
  public var maximum: Float
  /// What one step changes (the SDK's default is 0.05; VoiceOver steps use it). 0 for a
  /// fixed-volume device.
  public var increment: Float
  public var supportsMuting: Bool

  public init(
    minimum: Float = 0, maximum: Float = 1, increment: Float = 0.05, supportsMuting: Bool = true
  ) {
    self.minimum = minimum
    self.maximum = maximum
    self.increment = increment
    self.supportsMuting = supportsMuting
  }

  /// The receiver can't change its volume (a TV or soundbar that does it itself).
  public var isFixed: Bool { increment <= 0 || maximum <= minimum }

  /// A device volume as a 0...1 position on the slider.
  public func normalized(_ device: Float) -> Float {
    guard !isFixed else { return 0 }
    return min(1, max(0, (device - minimum) / (maximum - minimum)))
  }

  /// A slider position (0...1) as a device volume.
  public func device(fromNormalized level: Float) -> Float {
    minimum + min(1, max(0, level)) * (maximum - minimum)
  }

  /// One button step on the slider's 0...1 scale.
  public var normalizedStep: Float { isFixed ? 0 : increment / (maximum - minimum) }
}

/// The Cast speaker's volume, without the Cast SDK: what the Now Playing slider and the volume
/// popup show and change. The app's SDK adapter feeds it the session's volume (`sessionStarted`,
/// `received`) and carries out `hooks`.
///
/// - The phone's volume buttons only change the phone's volume (the SDK's
///   `physicalVolumeButtonsWillControlDeviceVolume` is off). The app notices a press as a change
///   of the phone's output volume and calls `phoneVolumeButtonPressed`, which shows the popup:
///   a slider (and mute) for the speaker, like Spotify's. The speaker's own volume changes
///   (from another sender, on the speaker itself) come back to `received`, which moves the
///   slider and the popup if it is showing, but never shows the popup.
/// - A change this model sent (the slider, a VoiceOver step) comes back too, late and in order:
///   for a second after the last send (or until the echo of that last value arrives) reports
///   change nothing, so a stale echo can't pull the thumb back; and while the slider is being
///   dragged what comes back is ignored, so it can't fight the finger.
/// - Sends are throttled to one per `sendInterval` (the slider moves 60 times a second); the
///   latest value is always sent, when the interval has passed or the finger lets go.
/// - The popup is shown only while a session is connected, the speaker's volume can be changed
///   (not a fixed-volume device) and the app is in the foreground (`wantsHardwareButtons`); the
///   app holds a quiet audio session for exactly that time, because the system reports the
///   phone's output volume only to an app whose session is active. It hides `popupHideDelay`
///   after the last press or touch, and never while the slider is being dragged.
@MainActor @Observable public final class CastVolumeModel {
  /// What the model asks of the app.
  public struct Hooks {
    /// Sets the receiver's volume (device scale, within the traits' range).
    public var setVolume: @MainActor (Float) -> Void = { _ in }
    public var setMuted: @MainActor (Bool) -> Void = { _ in }

    public init() {}
  }

  /// A Cast session is connected and told its volume.
  public private(set) var isConnected = false
  public private(set) var traits = CastVolumeTraits()
  /// The speaker's volume on the slider's 0...1 scale.
  public private(set) var level: Float = 0
  public private(set) var isMuted = false
  /// The slider is being dragged.
  public private(set) var isAdjusting = false
  /// The volume popup is showing.
  public private(set) var isPopupVisible = false
  /// Changes with every button press, so the view can announce the volume to VoiceOver.
  public private(set) var popupToken = 0
  /// The app is in the foreground and active (set by the app from the scene phase).
  public var isForeground = false {
    didSet {
      if !wantsHardwareButtons { hidePopup() }
      // Leaving the foreground cancels a drag without telling the slider; reports must flow.
      if oldValue && !isForeground { setAdjusting(false) }
    }
  }

  public typealias Sleep = @Sendable (Duration) async throws -> Void

  @ObservationIgnored public var hooks = Hooks()
  /// The last level sent from here, until the receiver's report of it comes back.
  @ObservationIgnored private var lastSent: Float?
  /// Until when the receiver's reports are taken for echoes of what was sent.
  @ObservationIgnored private var echoUntil: Date?
  /// A level waiting for the throttle (slider position, 0...1).
  @ObservationIgnored private var pending: Float?
  @ObservationIgnored private var lastSendAt: Date?
  @ObservationIgnored private var flushTask: Task<Void, Never>?
  @ObservationIgnored private var hideTask: Task<Void, Never>?
  /// Something holds the popup up (VoiceOver's focus is on it).
  @ObservationIgnored private var isPopupHeld = false
  @ObservationIgnored private let now: @MainActor () -> Date
  @ObservationIgnored private let sleep: Sleep

  public init(
    now: @escaping @MainActor () -> Date = { Date() },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    self.now = now
    self.sleep = sleep
  }

  /// The slider is usable: connected to a speaker that can change its volume.
  public var isAvailable: Bool { isConnected && !traits.isFixed }

  /// Whether the app should watch the phone's volume now, to show the popup on a button press
  /// (the system reports it only to an app with an active audio session).
  public var wantsHardwareButtons: Bool { isAvailable && isForeground }

  /// What the slider shows: empty while muted.
  public var sliderValue: Float { isMuted ? 0 : level }

  /// Whole percent for VoiceOver and the popup ("40").
  public var percent: Int { Int((sliderValue * 100).rounded()) }

  /// "40 percent", "Muted".
  public var accessibilityValue: String { isMuted ? "Muted" : "\(percent) percent" }

  // MARK: From the session

  /// A session started or resumed; `volume` is the receiver's, on its own scale.
  public func sessionStarted(volume: Float, muted: Bool, traits: CastVolumeTraits) {
    self.traits = traits
    level = traits.normalized(volume)
    isMuted = muted
    isConnected = true
    resetSending()
    isAdjusting = false
  }

  /// The session ended, failed or dropped: nothing to show or catch.
  public func sessionEnded() {
    isConnected = false
    isAdjusting = false
    resetSending()
    hidePopup()
  }

  private func resetSending() {
    flushTask?.cancel()
    flushTask = nil
    pending = nil
    lastSent = nil
    echoUntil = nil
    lastSendAt = nil
  }

  /// The receiver reported its volume (after any change, from here or anywhere else). The
  /// slider (and the popup, if it is showing) follows; the popup is never shown for this.
  public func received(volume: Float, muted: Bool) {
    guard isConnected else { return }
    // The finger decides while dragging; the receiver's last word arrives after it lets go.
    guard !isAdjusting else { return }
    let new = traits.normalized(volume)
    if let until = echoUntil, now() < until {
      // Still hearing back what was sent: only the echo of the last value ends that. Older
      // steps coming in late change nothing.
      guard let sent = lastSent, abs(sent - new) < Self.echoTolerance else { return }
      lastSent = nil
      echoUntil = nil
      level = new
      isMuted = muted
      return
    }
    level = new
    isMuted = muted
  }

  // MARK: From the user

  /// The slider's drag began or ended. Letting go sends the final value at once.
  public func setAdjusting(_ adjusting: Bool) {
    isAdjusting = adjusting
    restartHideTimer()
    if !adjusting { flush() }
  }

  /// The slider moved to `value` (0...1). Unmutes when it is raised from muted. The speaker
  /// hears of it at most once per `sendInterval`, and of the last value for certain.
  public func setLevel(_ value: Float) {
    guard isAvailable else { return }
    restartHideTimer()
    let clamped = min(1, max(0, value))
    level = clamped
    lastSent = clamped
    echoUntil = now().addingTimeInterval(Self.echoWindow)
    if isMuted && clamped > 0 {
      isMuted = false
      hooks.setMuted(false)
    }
    pending = clamped
    if let last = lastSendAt, now().timeIntervalSince(last) < Self.sendInterval {
      // Too soon: one trailing send carries the latest value.
      guard flushTask == nil else { return }
      let wait = Duration.milliseconds(Int(Self.sendInterval * 1000))
      flushTask = Task { [weak self, sleep] in
        try? await sleep(wait)
        guard !Task.isCancelled else { return }
        self?.flush()
      }
    } else {
      flush()
    }
  }

  /// Sends the waiting level now.
  private func flush() {
    flushTask?.cancel()
    flushTask = nil
    guard let value = pending else { return }
    pending = nil
    lastSendAt = now()
    // The echo window runs from the last send, not the last touch.
    echoUntil = lastSendAt?.addingTimeInterval(Self.echoWindow)
    hooks.setVolume(traits.device(fromNormalized: value))
  }

  /// One step (VoiceOver's increment/decrement on the slider).
  public func step(up: Bool) {
    guard isAvailable else { return }
    let delta = traits.normalizedStep * (up ? 1 : -1)
    // Rounded so repeated steps don't drift (0.05 added twenty times).
    setLevel(Self.rounded(sliderValue + delta))
  }

  public func toggleMuted() {
    guard isAvailable, traits.supportsMuting else { return }
    isMuted.toggle()
    hooks.setMuted(isMuted)
    restartHideTimer()
  }

  // MARK: Popup

  /// The phone's volume changed by a button press: shows the popup (or keeps it up) while the
  /// app is in front and the speaker can be controlled; otherwise there is no window to show
  /// it in, and nothing to show. The phone's own volume has already changed.
  public func phoneVolumeButtonPressed() {
    guard wantsHardwareButtons else { return }
    popupToken += 1
    isPopupVisible = true
    restartHideTimer()
  }

  /// The popup was touched: it stays another `popupHideDelay`.
  public func keepPopup() { restartHideTimer() }

  /// Holds the popup up while VoiceOver's focus is on it (someone listening to it can't be
  /// timed out); letting go starts the `popupHideDelay` again.
  public func setPopupHeld(_ held: Bool) {
    isPopupHeld = held
    restartHideTimer()
  }

  /// Hides the popup now (the user dismissed it, or it timed out).
  public func hidePopup() {
    hideTask?.cancel()
    hideTask = nil
    isPopupHeld = false
    isPopupVisible = false
  }

  /// Hides the popup `popupHideDelay` after the last press or touch; not while a finger is on
  /// the slider (letting go starts it again), or while it is held.
  private func restartHideTimer() {
    hideTask?.cancel()
    hideTask = nil
    guard isPopupVisible, !isAdjusting, !isPopupHeld else { return }
    hideTask = Task { [weak self, sleep] in
      try? await sleep(Self.popupHideDelay)
      guard !Task.isCancelled else { return }
      self?.hidePopup()
    }
  }

  /// How long the popup stays after the last press or touch.
  static let popupHideDelay = Duration.seconds(3)
  static let echoTolerance: Float = 0.011
  /// Seconds between sends while the slider moves.
  static let sendInterval: TimeInterval = 0.15
  /// Seconds after a send during which the receiver's reports are taken for its echoes.
  static let echoWindow: TimeInterval = 1

  static func rounded(_ value: Float) -> Float { (value * 1000).rounded() / 1000 }
}

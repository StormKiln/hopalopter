import Foundation
import MWPCore
import MWPKit
import Observation
import UIKit
import os

/// Opens the app: builds the `AppContainer`, or records that the family store couldn't be
/// opened so the app shows a blocking error with Retry.
@MainActor @Observable final class AppHost {
  private(set) var container: AppContainer?
  private(set) var openFailed = false

  init() { open() }

  func open() {
    guard container == nil else { return }
    do {
      container = try AppContainer()
      openFailed = false
    } catch {
      Logger(subsystem: "MagicWoods", category: "app")
        .fault("family store failed to open: \(error)")
      openFailed = true
    }
  }
}

/// Builds and owns every long-lived object, once, for the app's lifetime.
@MainActor @Observable final class AppContainer {
  let store: any FamilyStore
  let outbox: any SyncOutbox
  /// Sync credentials (Keychain); the sync engine reads and writes them.
  let credentials: any SyncCredentialsStoring
  /// Uploads this device's changes and applies the family's (see `wireSync`).
  let sync: SyncEngine
  /// For "Add a device" (`createPairingCode`); the engine has its own reference.
  let syncAPI: SyncAPI
  /// Which API hosts pairing links may name (Info.plist `MWPAllowedAPIHosts`).
  let pairingPolicy = PairingPolicy.fromInfoPlist()
  @ObservationIgnored private var syncTriggers: SyncTriggers?
  /// The id new writes carry: the server-issued one once paired, else the local Keychain id.
  let deviceIds: DeviceIdProvider
  /// Paired CDN + audio key; `didChange(endpoint:)` follows key rotations.
  let networkEndpoint: NetworkContentEndpointProvider
  private let defaults: UserDefaults
  /// Which family this device's listeners, places and queued changes belong to, kept after
  /// "Disconnect" so joining a different family clears them first (`SyncEngine.pair`).
  private let familyOwner: DefaultsFamilyOwner
  let catalog: CatalogStore
  let files: FileStore
  let downloads: DownloadManager
  let resumer: DownloadResumer
  /// Keeps each listener's next stories downloaded ("Keep the next stories ready").
  let autoDownloads: AutoDownloader
  let engine: PlaybackEngine
  let audio: AppAudio
  let profiles: ProfileService
  /// Hearts on stories, per listener.
  let favourites: FavouritesService
  /// What a story's heart shows and does for the selected listeners.
  let hearts: FavouritesModel
  let selection: ListenerSelection
  let who: WhoListeningModel
  let home: HomeModel
  /// What the kid screen shows (kid mode replaces the tabs with it).
  let kidScreen: KidScreenModel
  /// Search over the whole library (Home's search field).
  let search: SearchModel
  /// The microphone button next to it: listens on the device and fills the field.
  let voice: VoiceSearchModel
  /// CarPlay is showing the app: the phone must not record then (voice search is off).
  var isCarPlayConnected = false
  /// What the CarPlay screens can be asked to show, set while CarPlay is connected (voice
  /// requests from Siri use it: Listeners when nobody is selected, Now Playing once it plays).
  struct CarPlayActions {
    var showListeners: @MainActor () async -> Void
    var showNowPlaying: @MainActor () async -> Void
  }
  @ObservationIgnored var carPlayActions: CarPlayActions?
  let nowPlaying: NowPlayingModel
  /// The CarPlay lists (Continue, Stories, Listeners); `CarPlayTemplates` shows them.
  let carPlay: CarPlayModel
  /// Google Cast: the session state Now Playing shows, and the handover to and from the speaker.
  let cast: CastSessionModel
  /// The Cast speaker's volume: Now Playing's slider, the popup and the hardware buttons.
  let castVolume = CastVolumeModel()
  @ObservationIgnored private let castBridge: GoogleCastBridge
  @ObservationIgnored private var castController: CastController?
  @ObservationIgnored private var castQuestion: CastQuestionPresenter?
  @ObservationIgnored private var castVolumeHUD: CastVolumeHUD?
  @ObservationIgnored private var phoneVolume: PhoneVolumeObserver?
  /// Counts the changes of whether the phone's volume is watched, so a slow one that finishes
  /// after a newer one is ignored.
  @ObservationIgnored private var volumeWatchGeneration = 0

  /// Launch work (catalog, first profile read) finished: screens can decide what to show.
  private(set) var isReady = false
  /// Shows "Who's listening?" full screen (launch with no saved selection).
  var needsWhoListening = false
  var showNowPlaying = false
  /// A request to show a story's collection, on its season, scrolled to it: "Go to Season" from
  /// Now Playing or the mini player. The main view takes it and clears it.
  var collectionRequest: CollectionRequest?

  struct CollectionRequest: Equatable, Identifiable {
    let id = UUID()
    let place: StoryPlace
  }
  /// Family's grown-up check: its edits are unlocked while this is open. Each guarded thing has its
  /// own gate; this one belongs to Family alone.
  var familyGate = GrownUpGate()
  /// Kid mode's own grown-up check, held at the lock corner on the kid screen to leave. Never
  /// unlocks Family (or anything else), and is locked again the moment kid mode ends.
  var kidGate = GrownUpGate()
  /// Bumped when Home should reload (selection, playback or profile changes).
  private(set) var modelsVersion = 0
  /// Set by DEBUG `-StartScreen`; read once by the main view.
  var startScreen: StartScreen?

  // MARK: Pairing state

  /// A `mwp://pair` link opened from outside the app, waiting for Family → Connect (behind the
  /// grown-up check). Cleared when the Connect screen takes it.
  var pendingPairingURL: URL?
  /// The API of the last pairing link scanned or pasted in this session (for a typed code).
  @ObservationIgnored var lastPairingApiBase: URL?
  /// Pairing is running: profile edits are refused and playback stays unloaded.
  private(set) var isPairing = false
  @ObservationIgnored private var profileEditsInFlight = 0
  /// Pairing waiting for the in-flight profile edits to finish.
  @ObservationIgnored private var editsDrained: [CheckedContinuation<Void, Never>] = []
  /// The Connect screen, presented from the root so it survives onboarding → main tabs.
  var connectRequest: ConnectRequest?

  struct ConnectRequest: Identifiable {
    let id = UUID()
    /// A link to confirm, if Connect was opened by one.
    var url: URL?
  }

  /// "Join your family" was put aside (or this launch is a UI test that does not look at it).
  private(set) var joinYourFamilyDismissed: Bool

  /// The first-run start is showing: unpaired, nobody added, not put aside.
  var showsJoinYourFamily: Bool {
    sync.status == .notConnected
      && FirstRunJoin.shouldShow(
        credentials: credentials.load(), owner: familyOwner.load(),
        hasListeners: !profiles.profiles.isEmpty,
        dismissed: joinYourFamilyDismissed)
  }

  /// "Look around first": not offered again on this device.
  func dismissJoinYourFamily() {
    FirstRunJoin.dismiss(defaults)
    joinYourFamilyDismissed = true
  }

  /// This device holds a family's data: it is paired, or was and still has that family's
  /// listeners and places. Joining then needs a grown-up's confirmation (a different family clears
  /// them). Unreadable credentials count: they may be a family's.
  var holdsFamilyData: Bool {
    switch credentials.load() {
    case .paired, .unavailable: true
    case .notPaired: familyOwner.load() != nil
    }
  }

  /// A pairing link may open Connect without the grown-up check only on a never-paired device.
  var mayConnectWithoutGrownUpCheck: Bool {
    PairingGate.mayOpenWithoutGrownUpCheck(credentials.load(), owner: familyOwner.load())
  }

  @ObservationIgnored private var collectionModels: [String: CollectionModel] = [:]
  @ObservationIgnored private let log = Logger(subsystem: "MagicWoods", category: "app")
  static let allowCellularKey = "mwp.downloads.allowCellular"

  /// Where this launch keeps its state: the app's own folders, or under `-UITestFixture`
  /// (DEBUG) a temporary folder and defaults suite wiped at every launch, with the family
  /// store in memory.
  private struct Storage {
    let support: URL
    let defaults: UserDefaults
    let filesRoot: URL
    let storeURL: URL?
    var credentials: any SyncCredentialsStoring = KeychainSyncCredentialsStore()

    static func make() -> Storage {
      #if DEBUG
        if DebugLaunch.isUITestFixture {
          let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-fixture", isDirectory: true)
          try? FileManager.default.removeItem(at: root)
          try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
          let suite = "mwp.uitest-fixture"
          UserDefaults().removePersistentDomain(forName: suite)
          // Its own Keychain item, forgotten at every launch like the rest of the fixture.
          let credentials = KeychainSyncCredentialsStore(
            store: KeychainStore(service: "mwp.sync.uitest-fixture"))
          credentials.clear()
          return Storage(
            support: root, defaults: UserDefaults(suiteName: suite) ?? .standard,
            filesRoot: root.appendingPathComponent("Audio", isDirectory: true), storeURL: nil,
            credentials: credentials)
        }
      #endif
      let support =
        (try? FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
          create: true)) ?? FileManager.default.temporaryDirectory
      return Storage(
        support: support, defaults: .standard, filesRoot: FileStore.defaultRoot(),
        storeURL: support.appendingPathComponent("Family.store"))
    }
  }

  /// Throws when the family store can't be opened: `AppHost` then blocks the app rather than
  /// silently keeping everyone's places in memory for this session only.
  init() throws {
    let storage = Storage.make()
    let support = storage.support
    let defaults = storage.defaults
    self.defaults = defaults
    familyOwner = DefaultsFamilyOwner(defaults: defaults)
    #if DEBUG
      joinYourFamilyDismissed =
        FirstRunJoin.isDismissed(defaults)
        || (DebugLaunch.isUITestFixture && !DebugLaunch.showsFirstRunJoin)
      syncAPI = DebugFakeFamilies.isOn ? DebugFakeFamilies.api() : SyncAPI()
    #else
      joinYourFamilyDismissed = FirstRunJoin.isDismissed(defaults)
      syncAPI = SyncAPI()
    #endif
    #if DEBUG
      try DebugLaunch.simulateStoreFailureOnce()
      DebugLaunch.seedKidModeIfRequested(defaults)
      DebugLaunch.seedFamilyOwnerIfRequested(defaults)
      DebugLaunch.seedAutoDownloadIfRequested(defaults)
    #endif
    let stack = try SwiftDataStack.make(url: storage.storeURL)
    store = stack.store
    outbox = stack.outbox
    let credentials = storage.credentials
    self.credentials = credentials
    let deviceIds = DeviceIdProvider(local: DeviceIdentity.current(), credentials: credentials)
    self.deviceIds = deviceIds
    let deviceId: @MainActor () -> String = { deviceIds.resolve() }
    let networkEndpoint = NetworkContentEndpointProvider(credentials: credentials)
    self.networkEndpoint = networkEndpoint
    let clock = SystemClock()

    let provider: CompositeContentEndpointProvider
    let downloadConfiguration: URLSessionConfiguration
    #if DEBUG
      // Paired content first; unpaired DEBUG builds fall back to the bundled DevContent.
      provider = CompositeContentEndpointProvider([
        networkEndpoint,
        DevContentEndpointProvider(
          bundleSubdirectory: DebugLaunch.isUITestFixture ? "UITestContent" : "DevContent"),
      ])
      // DevContent is served from file URLs, which background sessions can't fetch.
      downloadConfiguration = .default
    #else
      provider = CompositeContentEndpointProvider([networkEndpoint])
      downloadConfiguration = .background(withIdentifier: DownloadManager.backgroundIdentifier)
    #endif

    catalog = CatalogStore(
      provider: provider,
      cacheDirectory: support.appendingPathComponent("Catalog", isDirectory: true))
    files = FileStore(root: storage.filesRoot)
    downloads = DownloadManager(
      files: files, endpoint: provider, configuration: downloadConfiguration,
      removedCollections: RemovedCollections(defaults: defaults),
      removedStories: RemovedCollections(defaults: defaults, key: RemovedCollections.storiesKey))
    downloads.allowCellular = defaults.bool(forKey: Self.allowCellularKey)
    downloads.freeSpace = { [files] in
      VolumeSpace.read(at: files.root, for: .important)?.available
    }
    // Finishing interrupted and failed stories is the resumer's job; a collection that is only
    // partly downloaded is what the next-stories window leaves behind, not an interrupted one.
    resumer = DownloadResumer(downloads: downloads, resumesCollections: false)
    autoDownloads = AutoDownloader(
      queue: downloads, files: files, store: store, defaults: defaults,
      index: { [catalog] in catalog.index },
      isLowPowerMode: { ProcessInfo.processInfo.isLowPowerModeEnabled },
      space: { [files] in Self.volumeSpace(at: files.root) })
    let localPlayer = AVQueueAudioPlayer()
    let reachability = NetworkReachability()  // kept alive by the closures below
    #if DEBUG
      // The UI-test fixture serves its audio from the bundle, whatever the network is doing.
      let gatesDownloadsOnNetwork = !DebugLaunch.isUITestFixture
    #else
      let gatesDownloadsOnNetwork = true
    #endif
    if gatesDownloadsOnNetwork {
      downloads.link = { reachability.link }
      downloads.isConstrained = { reachability.isConstrained }
      reachability.onLinkChange { [downloads] in
        Task { @MainActor in downloads.networkChanged() }
      }
    }
    engine = PlaybackEngine(
      player: localPlayer, catalog: catalog, endpoint: provider, files: files,
      prefetcher: nil, store: store, outbox: outbox, deviceId: deviceId, clock: clock,
      sleepTimer: SleepTimer(store: UserDefaultsBedtimeRunStore(defaults: defaults)),
      isOnline: { reachability.isOnline })
    downloads.isInUse = { [engine] id in engine.episodesInUse.contains(id) }
    // The next stories follow the listeners: a story starting or ending moves a place.
    engine.onPlaceChanged = { [autoDownloads] in autoDownloads.requestRun() }
    audio = AppAudio(engine: engine, catalog: catalog)
    profiles = ProfileService(store: store, outbox: outbox, deviceId: deviceId, clock: clock)
    favourites = FavouritesService(
      store: store, outbox: outbox, deviceId: deviceId, clock: clock)
    selection = ListenerSelection(defaults: defaults)
    hearts = FavouritesModel(favourites: favourites, profiles: profiles, selection: selection)
    // Until the first profile read completes, nothing may prune the saved selection.
    selection.reconcile(with: [], loaded: false)
    who = WhoListeningModel(profiles: profiles, selection: selection)
    home = HomeModel(
      catalog: catalog, engine: engine, store: store, profiles: profiles, favourites: favourites,
      selection: selection, defaults: defaults)
    kidScreen = KidScreenModel(home: home, catalog: catalog)
    search = SearchModel(
      catalog: catalog, engine: engine, store: store, profiles: profiles, selection: selection)
    voice = VoiceSearchModel(
      search: search, engine: engine, catalog: catalog, recognizer: Self.makeSpeechRecognizer(),
      audio: audio.session, timing: Self.voiceTiming)
    nowPlaying = NowPlayingModel(engine: engine, catalog: catalog, profiles: profiles)
    carPlay = CarPlayModel(home: home, who: who, catalog: catalog, engine: engine, store: store)
    sync = SyncEngine(
      api: syncAPI, credentials: credentials, outbox: stack.outbox, store: store,
      owner: familyOwner, clock: clock)
    let castBridge = GoogleCastBridge()
    self.castBridge = castBridge
    cast = CastSessionModel(
      engine: engine, castPlayer: CastAudioPlayer(remote: castBridge),
      endpoint: provider, catalog: catalog,
      resumeMarker: UserDefaultsCastResumeMarker(defaults: defaults))
    audio.isPairing = { [weak self] in self?.isPairing ?? false }
    voice.isCarPlayActive = { [weak self] in self?.isCarPlayConnected ?? false }
    wireSync()
    wireCast()
    // Launched into the background (a Cast session the system resumed, a CarPlay connection): the
    // app is not in front, whatever the first scene event says.
    if UIApplication.shared.applicationState == .background { cast.noteAppBackgrounded() }
    watchLowPowerMode()
  }

  private static func volumeSpace(at root: URL) -> VolumeSpace? {
    #if DEBUG
      if let fake = DebugLaunch.fixtureVolumeSpace { return fake }
    #endif
    return VolumeSpace.read(at: root, for: .opportunistic)
  }

  /// Low Power Mode stops automatic downloads; leaving it starts them again.
  private func watchLowPowerMode() {
    // The container lives as long as the app, so the observer is never removed.
    _ = NotificationCenter.default.addObserver(
      forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
    ) { [autoDownloads] _ in
      Task { @MainActor in autoDownloads.requestRun() }
    }
  }

  // MARK: Voice search

  private static func makeSpeechRecognizer() -> any SpeechRecognizing {
    #if DEBUG
      if let fake = DebugLaunch.fakeSpeech {
        return DebugFakeSpeechRecognizer(
          words: fake, alternatives: DebugLaunch.fakeSpeechAlternatives)
      }
    #endif
    return SystemSpeechRecognizer()
  }

  private static var voiceTiming: VoiceSearchModel.Timing {
    #if DEBUG
      return DebugLaunch.voiceTiming
    #else
      return VoiceSearchModel.Timing()
    #endif
  }

  // MARK: Cast

  /// Session events go to `cast`; it hands playback to the speaker and back.
  private func wireCast() {
    var hooks = CastSessionModel.Hooks()
    hooks.endSession = { [weak self] in self?.castController?.endSession() }
    hooks.stopCasting = { [weak self] in self?.castController?.stopCasting() }
    hooks.startSession = { [weak self] device in
      self?.castController?.startSession(deviceID: device) ?? false
    }
    hooks.disconnect = { [weak self] in self?.castController?.disconnect() }
    hooks.speakerSighting = { [weak self] device in
      self?.castController?.sighting(deviceID: device)
    }
    hooks.speakerLeft = { [weak self] in self?.castController?.speakerLeft() }
    hooks.rescanSpeakers = { [weak self] in self?.castController?.rescanSpeakers() }
    hooks.rescanFinished = { [weak self] in self?.castController?.rescanFinished() }
    hooks.refreshReceiver = { [weak self] in self?.castController?.refreshReceiver() }
    hooks.receiverMedia = { [weak self] in self?.castController?.receiverMedia() }
    hooks.receiverAnswers = { [weak self] in
      await self?.castController?.receiverAnswers() ?? true
    }
    hooks.reconnectSession = { [weak self] in
      self?.castController?.reconnectSession() ?? false
    }
    hooks.activateLocalAudio = { [audio] in await audio.session.activate() }
    // The speaker is the grown-ups' to take over, never a child's.
    hooks.mayReconnect = { [weak self] in self?.selection.kidMode.isOn != true }
    hooks.isCarPlayConnected = { [weak self] in self?.isCarPlayConnected ?? false }
    hooks.deactivateLocalAudio = { [audio] in await audio.session.deactivateIfIdle() }
    hooks.savePoint = { [weak self] in self?.requestSync(.savePoint) }
    // A story the speaker already plays after a relaunch is adopted for whoever is selected.
    hooks.listeners = { [weak self] in self?.selection.selectedIds ?? [] }
    cast.hooks = hooks
    let marker = UserDefaultsCastResumeMarker(defaults: defaults)
    let probes = CastDiagProbes(
      resumeMarkerAge: { marker.load().map { Date().timeIntervalSince($0) } },
      audio: { [audio] in (audio.session.isActive, audio.session.isWatchingVolume) },
      showsPause: { [engine] in engine.isPlaying })
    castController = CastController(
      model: cast, volume: castVolume, bridge: castBridge, probes: probes)
    castQuestion = CastQuestionPresenter(model: cast)
    audio.nowPlaying.diagContext = { [weak self] in self?.castController?.diagCommandFields() ?? []
    }
    phoneVolume = PhoneVolumeObserver { [castVolume] in castVolume.phoneVolumeButtonPressed() }
    // Activating the quiet session (also again after a call or voice search) can move the
    // reported volume: that is not a press.
    audio.session.onVolumeWatchActivated = { [weak self] in self?.phoneVolume?.rebaseline() }
    watchHardwareVolumeButtons()
    castVolumeHUD = CastVolumeHUD(
      model: castVolume, deviceName: { [weak self] in self?.cast.deviceName })
  }

  /// While a speaker is connected and the app is in front, the audio session is kept active
  /// (quietly: `AudioSessionController.setVolumeWatch`) so the system reports the phone's
  /// volume, and a press of its buttons (a change of that volume) shows the speaker's volume
  /// popup. The buttons themselves are left to the system: they change the phone's volume.
  private func watchHardwareVolumeButtons() {
    withObservationTracking {
      _ = castVolume.wantsHardwareButtons
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.watchHardwareVolumeButtons()  // re-arm before awaiting, so no change is missed
        let wants = self.castVolume.wantsHardwareButtons
        self.volumeWatchGeneration += 1
        let generation = self.volumeWatchGeneration
        await self.audio.session.setVolumeWatch(wants)
        // A newer change has taken over while this waited: its outcome is the one that counts.
        guard generation == self.volumeWatchGeneration else { return }
        if wants { self.phoneVolume?.start() } else { self.phoneVolume?.stop() }
      }
    }
  }

  // MARK: Sync

  /// Engine callbacks. They run after a run has finished, so they may request more syncs.
  private func wireSync() {
    sync.onPaired = { [deviceIds] deviceId in deviceIds.didPair(deviceId: deviceId) }
    sync.onFamilyDataCleared = { [weak self] in await self?.forgetPreviousFamily() }
    sync.onAudioKeyChanged = { [weak self] endpoint in
      guard let self else { return }
      // A run that finished just after "Disconnect" may still report a key: ignore it.
      guard case .paired = self.credentials.load() else { return }
      self.networkEndpoint.didChange(endpoint: endpoint)
      self.cast.send(.audioKeyChanged)  // a story on the speaker reloads under the new key
      Task { await self.contentEndpointChanged() }
    }
    sync.onRemoteChanges = { [weak self] in
      guard let self else { return }
      do {
        try await self.who.refresh()
      } catch {
        self.log.error("profile read after sync failed: \(error)")
      }
      await self.listenersChanged()
      self.autoDownloads.requestRun()  // someone's place may have moved
    }
    // The first run has settled what the family has: only now is a profile or place that is not
    // here really missing (see `AutoDownloader.syncFinished`).
    sync.onRunFinished = { [weak self] in self?.autoDownloads.syncFinished() }
    // Pairing pulls the family's history in the sync that follows it: places read before it has
    // finished would look like "never played". The engine says when that sync is about to start
    // (after any run before it is over), so a run's end that belongs to the old state can't
    // reopen the gate.
    sync.onPairingDrainStarting = { [weak self] in self?.autoDownloads.syncStarting() }
  }

  /// The engine cleared the previous family's store and queue (and has not yet saved the new
  /// family's credentials): forget what this device keeps beside them (who was listening, kid
  /// mode, a bedtime, a resuming speaker, the household's own "After bedtime" link) and empty the
  /// screens' models, so nothing of the old family can be offered, chosen, or written into the new
  /// one. Downloads and the app's other settings are the device's and stay.
  private func forgetPreviousFamily() async {
    FamilyLocalState.clear(defaults)
    selection.resetForNewFamily()
    home.setBedtimeLink("")
    releaseKidHold()
    holdEmptySelection = false
    needsWhoListening = false
    pendingListeners?.cancel()
    pendingListeners = nil
    // Not left to the store read: if it fails the old family's names must still be gone.
    profiles.forgetAll()
    who.reconcile()
    do {
      try await who.refresh()
    } catch {
      log.error("profile read after clearing the previous family failed: \(error)")
    }
    await refreshModels()
  }

  /// The CDN or audio key changed (pairing, rotation, disconnect): reload the catalog with it
  /// and retry downloads that failed under the old one.
  private func contentEndpointChanged() async {
    await catalog.reloadEndpoint()
    updateSiriVocabulary()
    if let index = catalog.index { await resumer.resume(index: index) }
    autoDownloads.requestRun()
    await refreshModels()
  }

  func requestSync(_ reason: SyncReason) {
    guard isReady else { return }
    sync.requestSync(reason: reason)
  }

  /// The API base of the family this device is paired with, if any.
  var pairedApiBase: URL? {
    if case .paired(let c) = credentials.load() { return c.apiBase }
    return nil
  }

  /// A `mwp://` link was opened: Family → Connect shows it once the grown-up check passes.
  func openPairingURL(_ url: URL) {
    guard url.scheme?.lowercased() == "mwp" else { return }
    pendingPairingURL = url
  }

  /// Joins a family. Quiesces first, so no recorder or profile write is live while the device
  /// id switches: profile edits are refused, in-flight ones finish, and the story is unloaded
  /// (place saved) and the audio session let go. Nothing resumes afterwards.
  ///
  /// Returns once the device is paired (credentials saved, outbox rewritten). The family's data
  /// then streams in through the background sync; `onRemoteChanges` refreshes the screens.
  func pair(_ link: PairingLink, deviceName: String, replacingExisting: Bool) async throws {
    guard !isPairing else { throw SyncEngineError.pairingInProgress }
    isPairing = true
    defer { isPairing = false }
    if profileEditsInFlight > 0 {
      await withCheckedContinuation { editsDrained.append($0) }
    }
    showNowPlaying = false
    await audio.stopForPairing()
    try await sync.pair(link, deviceName: deviceName, replacingExisting: replacingExisting)
    // A selection change made while the old family was being cleared must not offer anyone.
    pendingListeners?.cancel()
    pendingListeners = nil
    isPairing = false  // the new device id is in place: edits may go on during the first drain
    await contentEndpointChanged()
    do {
      try await who.refresh()
    } catch {
      log.error("profile read after pairing failed: \(error)")
    }
    await listenersChanged()
  }

  /// Forgets the family on this device. Local profiles, places and listens stay.
  func disconnectSync() async {
    showNowPlaying = false
    await audio.stopForPairing()  // the next writes carry the local id again
    sync.disconnect()
    await contentEndpointChanged()
  }

  // MARK: Profile edits (refused while pairing; each one triggers a sync)

  struct PairingInProgress: Error {}

  private func profileEdit<T>(_ body: () async throws -> T) async throws -> T {
    guard !isPairing else { throw PairingInProgress() }
    profileEditsInFlight += 1
    defer {
      profileEditsInFlight -= 1
      if profileEditsInFlight == 0 {
        let waiters = editsDrained
        editsDrained = []
        for waiter in waiters { waiter.resume() }
      }
    }
    let result = try await body()
    requestSync(.profileEdit)
    return result
  }

  func createProfile(
    name: String, symbol: String, colorHex: String, kind: ListenerKind = .kid
  ) async throws -> Profile {
    try await profileEdit {
      try await profiles.create(name: name, symbol: symbol, colorHex: colorHex, kind: kind)
    }
  }

  func updateProfile(_ p: Profile) async throws {
    try await profileEdit { try await profiles.update(p) }
  }

  func deleteProfile(id: String) async throws {
    try await profileEdit { try await profiles.delete(id: id) }
  }

  #if DEBUG
    /// The current device id (for DEBUG seeding).
    var deviceId: String { deviceIds.resolve() }
  #endif

  // MARK: Launch

  private var started = false

  func start() async {
    guard !started else { return }
    started = true
    // A device disconnected before this build recorded whose data it holds: say so now, so the
    // next family it joins asks first and clears (`FamilyOwnerMigration`).
    await FamilyOwnerMigration.run(
      owner: familyOwner, credentials: credentials, store: store, outbox: outbox,
      localDeviceId: deviceIds.resolve(), standing: DeviceIdentity.standing(), defaults: defaults)
    await catalog.load()
    updateSiriVocabulary()
    do {
      try await who.refresh()
    } catch {
      log.error("profile read failed: \(error)")
    }
    #if DEBUG
      await DebugLaunch.apply(to: self)
    #endif
    needsWhoListening = !profiles.profiles.isEmpty && who.selectedProfiles.isEmpty
    showKidModeRemovalNotice()
    await listenersChanged()
    isReady = true
    adoptDownloads()
    // Once, after listeners got a kind: read the family's changes again for the kinds an older
    // build dropped (`RereadForListenerKinds`).
    RereadForListenerKinds.runOnce(defaults: defaults, credentials: credentials)
    sync.requestSync(reason: .launch)
    let triggers = SyncTriggers(engine: engine) { [weak self] in self?.requestSync($0) }
    triggers.start()
    syncTriggers = triggers
    #if DEBUG
      await DebugLaunch.applyStartScreen(to: self)
    #endif
  }

  /// Home's pull to refresh: loads the catalog again, and tells Siri if its titles changed.
  func reloadCatalog() async {
    await catalog.load()
    updateSiriVocabulary()
    autoDownloads.requestRun()
  }

  /// After every catalog load: Siri hears the stories' names (see `SiriVocabulary`).
  private func updateSiriVocabulary() {
    if let index = catalog.index { SiriVocabulary.update(from: index) }
  }

  /// Siri can ask for a story before any screen has shown (the app is launched in the background
  /// for it): runs the launch work if nobody has, and waits for it. False when it doesn't finish
  /// in time.
  func readyForVoice(timeout: Duration = .seconds(10)) async -> Bool {
    await start()
    let deadline = ContinuousClock.now + timeout
    while !isReady, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    return isReady
  }

  /// Re-attaches to background downloads that kept running while the app was closed, finishes
  /// interrupted stories (never ones the user removed) and keeps the next stories ready.
  private func adoptDownloads() {
    autoDownloads.requestRun()
    guard let index = catalog.index else { return }
    Task { await resumer.resume(index: index) }
  }

  /// The app became active: retry downloads that failed (at most every few minutes).
  func didBecomeActive() {
    guard started, isReady else { return }
    requestSync(.foreground)
    autoDownloads.requestRun()  // Low Power Mode or space may have changed while away
    guard let index = catalog.index else { return }
    Task { await resumer.resumeIfDue(index: index) }
  }

  // MARK: Changes

  /// Which listener choosers are open (the phone's "Who's listening?", CarPlay's Listeners
  /// tab): selection changes wait until the last one closes, so picking (and briefly having
  /// nobody selected) never stops or re-records the story.
  @ObservationIgnored private var choosing = ListenerChoosing()
  var isChoosingListeners: Bool { choosing.isChoosing }
  /// A chooser closed with nobody selected while the story played: it keeps its listeners
  /// (no stop) until someone is selected or a story is started.
  @ObservationIgnored private var holdEmptySelection = false
  /// Kid mode ended while this story played: it keeps the child as its listener, whatever the
  /// grown-ups' selection is, while it is the loaded story. Once another story loads (it ended,
  /// Next, Previous, a chosen one) or a chooser opens, the grown-ups' selection applies
  /// (`KidModeFlow`). The engine itself starts that next story for them
  /// (`PlaybackEngine.listenerHandOver`); `watchHeldStory` then lets the hold go.
  @ObservationIgnored private var heldKidStoryId: String?
  /// Which `watchHeldStory` is the live one: an older one (kid mode entered and left again on
  /// the same story) does nothing when it fires.
  @ObservationIgnored private var heldWatchGeneration = 0

  /// The hold ends: the grown-ups' selection applies to whatever is loaded, and the engine no
  /// longer has a hand-over for it.
  private func releaseKidHold() {
    heldKidStoryId = nil
    heldWatchGeneration += 1
    engine.handOverListeners(nil)
  }

  /// A chooser opened: a debounced change from before it must not land mid-choice.
  func beginChoosingListeners(_ chooser: ListenerChooser = .phone) {
    choosing.begin(chooser)
    releaseKidHold()  // the chooser's result is applied when it closes
    pendingListeners?.cancel()
    pendingListeners = nil
  }

  /// A chooser closed: once the last one has, apply the selection once.
  func endChoosingListeners(_ chooser: ListenerChooser = .phone) {
    guard choosing.end(chooser) else { return }
    holdEmptySelection = ListenerChoosing.holdsEmptySelection(
      choosingEnded: true, isPlaying: engine.isPlaying)
    Task { await listenersChanged() }
  }

  /// Selection or profiles changed (or launch finished): the engine follows the selection,
  /// then models reload. With nobody (still existing) selected, a loaded story is stopped
  /// (place saved, nothing more recorded) and "Who's listening?" is shown.
  func listenersChanged() async {
    who.reconcile()
    showKidModeRemovalNotice()
    let live = Set(profiles.profiles.filter { !$0.deleted }.map(\.id))
    if selection.selectedIds.contains(where: live.contains) { holdEmptySelection = false }
    if let held = heldKidStoryId, engine.current?.id == held {
      // Whoever the grown-ups have selected by the time the next story starts.
      engine.handOverListeners(
        KidModeFlow.handOver(story: held, selected: selection.selectedIds, live: live))
    }
    switch ListenerSync.action(
      selected: selection.selectedIds, engineListeners: engine.listeners, liveProfileIds: live,
      profilesLoaded: who.hasLoaded, storyLoaded: engine.current != nil,
      holdEmptySelection: holdEmptySelection,
      holdListeners: KidModeFlow.Outcome(heldStoryId: heldKidStoryId)
        .holds(loadedStory: engine.current?.id),
      choosing: isChoosingListeners)
    {
    case .none: break
    case .change(let ids): await engine.changeListeners(ids)
    case .askWhoIsListening(let stop):
      holdEmptySelection = false
      if stop {
        showNowPlaying = false
        await engine.stop()
      }
      if !live.isEmpty { needsWhoListening = true }
    }
    await refreshModels()
  }

  /// Kid mode's listener was deleted: "Who's listening?" opens once so a grown-up sees the notice
  /// (it stays until a grown-up holds it to dismiss it), even when the grown-ups' selection came
  /// back.
  private func showKidModeRemovalNotice() {
    guard selection.kidMode.removedNoticePending else {
      kidModeRemovalShown = false
      return
    }
    guard !kidModeRemovalShown, !profiles.profiles.isEmpty else { return }
    needsWhoListening = true
    kidModeRemovalShown = true
  }

  @ObservationIgnored private var kidModeRemovalShown = false
  @ObservationIgnored private var pendingListeners: Task<Void, Never>?

  /// Called on every selection change. Ignored while "Who's listening?" is open (it applies
  /// the result when it closes); otherwise coalesced with a short debounce.
  func selectionDidChange() {
    guard !isChoosingListeners else { return }
    pendingListeners?.cancel()
    pendingListeners = Task {
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled else { return }
      await listenersChanged()
    }
  }

  /// Profiles were created, edited or deleted.
  func profilesChanged() async {
    await listenersChanged()
  }

  /// Reloads Home and tells open collection screens to reload (each refreshes itself when
  /// `modelsVersion` changes, so off-screen collections cost nothing). Overlapping calls are
  /// coalesced by the models.
  func refreshModels() async {
    modelsVersion += 1
    do {
      try await favourites.refresh()
    } catch {
      log.error("favourites read failed: \(error)")
    }
    await home.refresh()
  }

  /// Collection models, most recently used last; capped so old ones are let go.
  @ObservationIgnored private var collectionOrder: [String] = []
  static let maxCollectionModels = 4

  func collectionModel(_ id: String) -> CollectionModel {
    collectionOrder.removeAll { $0 == id }
    collectionOrder.append(id)
    if let model = collectionModels[id] { return model }
    let downloads = downloads
    let model = CollectionModel(
      collectionId: id, catalog: catalog, engine: engine, store: store, profiles: profiles,
      selection: selection, downloadState: { downloads.state[$0] })
    collectionModels[id] = model
    while collectionOrder.count > Self.maxCollectionModels {
      collectionModels[collectionOrder.removeFirst()] = nil
    }
    return model
  }

  /// Closes Now Playing and shows the loaded story's collection, on its season, scrolled to the
  /// story (see `MainView.show(_:)`). Does nothing when nothing is loaded.
  func goToCurrentSeason() {
    guard let place = nowPlaying.place else { return }
    showNowPlaying = false
    collectionRequest = CollectionRequest(place: place)
  }

  // MARK: Kid mode

  /// Starts kid mode for `profileId`, once Family's grown-up check is open (the row that calls
  /// this is only there then). A story that is playing carries on, with the child as its
  /// listener from then on; one that is paused is put away first (its place saved for the
  /// grown-ups it was for), so the child's own Continue shows (`KidModeFlow`). Family is locked
  /// again, so the grown-up's unlock does not outlast the hand-over. False when nothing changed.
  @discardableResult
  func startKidMode(profileId: String) async -> Bool {
    guard !isPairing,
      await KidModeFlow.enter(
        profileId: profileId, gate: familyGate, selection: selection, engine: engine) != nil
    else { return false }
    familyGate.lock()
    kidGate.lock()
    releaseKidHold()
    showNowPlaying = false
    await listenersChanged()
    return true
  }

  /// Leaves kid mode once the lock corner's hold has opened `kidGate`, and locks it again. A
  /// story that is playing carries on with the child still its listener, whatever the grown-ups
  /// had chosen (held until they choose or pick a story); a paused one is put away first
  /// (`KidModeFlow`). Whatever happens the gate ends locked: a gate left open would make the
  /// next hold on the corner a no-op.
  @discardableResult
  func leaveKidMode() async -> Bool {
    defer { kidGate.lock() }
    let live = Set(profiles.profiles.filter { !$0.deleted }.map(\.id))
    guard
      let outcome = await KidModeFlow.leave(
        gate: kidGate, selection: selection, engine: engine, liveProfileIds: live)
    else { return false }
    heldKidStoryId = outcome.heldStoryId
    watchHeldStory()
    await listenersChanged()
    return true
  }

  /// The hold covers only the story that was playing when kid mode ended. When the loaded story
  /// changes, for any reason (it ended, Next or Previous from Now Playing, the lock screen,
  /// CarPlay or Siri, a story chosen anywhere), the hold ends. The engine has by then started
  /// the new story for the grown-ups (`PlaybackEngine.listenerHandOver`); this reconciles with
  /// the selection (nobody chosen: it stopped, so ask who's listening). Observed here, not in a
  /// view, so it holds with no screen up.
  private func watchHeldStory() {
    guard heldKidStoryId != nil else { return }
    heldWatchGeneration += 1
    let generation = heldWatchGeneration
    withObservationTracking {
      _ = engine.current
    } onChange: { [weak self] in
      Task { @MainActor in await self?.heldStoryMayHaveChanged(generation) }
    }
  }

  private func heldStoryMayHaveChanged(_ generation: Int) async {
    guard generation == heldWatchGeneration, let held = heldKidStoryId else { return }
    if engine.current?.id == held {
      watchHeldStory()  // re-arm before anything else can change it
      return
    }
    releaseKidHold()
    let wasAsking = needsWhoListening
    await listenersChanged()
    // The story after the held one wasn't started for nobody: ask, here and in the car, as Siri does.
    if needsWhoListening, !wasAsking { await carPlayActions?.showListeners() }
  }

  // MARK: Favourites

  /// A heart was tapped: hearts the story for the selected listeners, or clears it when all of
  /// them have it. Goes through `profileEdit`, like the other family edits: refused while
  /// pairing (the device id is about to change), waited for by `pair`, and followed by a sync.
  func toggleFavourite(_ episodeId: String) async {
    do {
      _ = try await profileEdit { try await hearts.toggle(episodeId) }
    } catch is PairingInProgress {
      return
    } catch {
      log.error("heart failed: \(error)")
    }
  }

  // MARK: Playback

  /// Plays for the selected listeners; with nobody selected, asks who's listening instead.
  /// False when nothing was started (pairing, nobody selected, or cancelled while held for Cast).
  @discardableResult
  func play(_ episodeId: String, reason: StartReason = .userSelected) async -> Bool {
    guard !isPairing else { return false }
    guard !selection.selectedIds.isEmpty else {
      needsWhoListening = true
      return false
    }
    holdEmptySelection = false
    // Released once it started (not before: a start cancelled while held for Cast leaves the
    // held story playing for the child).
    let started = await audio.play(
      episodeId: episodeId, listeners: selection.selectedIds, reason: reason)
    if started { releaseKidHold() }
    return started
  }

  /// Play favourites: the selected listeners' hearts in library order, or shuffled once when the
  /// toggle is on; stops after the last. With nobody selected it asks who's listening, as a story
  /// does.
  func playFavourites() async {
    guard !isPairing else { return }
    if !selection.selectedIds.isEmpty { holdEmptySelection = false }  // as `play(_:)`
    let outcome = await home.playFavourites { [audio, weak self] ids, shuffled, listeners in
      let dropped = audio.engine.droppedStarts
      await audio.play(list: ids, shuffled: shuffled, listeners: listeners)
      guard audio.engine.droppedStarts == dropped else { return }  // nothing started
      self?.releaseKidHold()  // a list is a different story from the held one
    }
    if outcome == .needsListeners { needsWhoListening = true }
  }

  /// Start bedtime: the Continue story and a sleep timer of the Bedtime count (see
  /// `HomeModel.startBedtime`). Plays through `play(_:)`, so Cast and the offline message are the
  /// ordinary ones. With nobody selected it asks who's listening, as a story does.
  func startBedtime() async {
    guard !isPairing else { return }
    // The hold is not released here: when the held story is already playing, bedtime carries it on
    // (no `play`), so it stays the child's, and the grown-ups' from the next story. `play(_:)`
    // releases it when bedtime does start a story.
    if !selection.selectedIds.isEmpty { holdEmptySelection = false }
    let outcome = await home.startBedtime(
      play: { [self] id in await play(id) },
      setTimer: { [audio] mode in audio.setSleepTimer(mode) })
    if outcome == .needsListeners { needsWhoListening = true }
  }

  /// The Continue card's Play: toggles when that story is already loaded.
  func playOrToggle(_ episodeId: String) async {
    if engine.current?.id == episodeId, engine.isLoaded {
      await audio.togglePlayPause()
    } else {
      await play(episodeId)
    }
  }

  /// CarPlay connected or went away. Voice search stops while it is showing the app.
  func carPlayConnectionChanged(connected: Bool) {
    isCarPlayConnected = connected
    if connected { Task { await voice.cancel() } }
  }

  /// CarPlay disconnected: pause a story playing here, save its place and sync it (a save
  /// point, like a pause on the phone).
  func carPlayDisconnected() async {
    await audio.pauseForCarDisconnect()
    requestSync(.savePoint)
  }

  func setAllowCellular(_ on: Bool) {
    downloads.allowCellular = on
    defaults.set(on, forKey: Self.allowCellularKey)
    // A download from an earlier launch that was stopped for the new setting is fetched again.
    autoDownloads.requestRun()
    if let index = catalog.index { Task { await resumer.resume(index: index) } }
  }
}

enum StartScreen: String {
  case who, home, collection, nowplaying, stories, family
}

#if DEBUG
  extension AppContainer {
    /// Unlocks the grown-up check (DEBUG launch arguments only).
    func debugUnlock() { familyGate.unlock() }

    /// Starts kid mode for `profileId` without a grown-up having held anything (DEBUG launch
    /// arguments only).
    func debugEnterKidMode(profileId: String) {
      var gate = GrownUpGate()
      gate.unlock()
      selection.enterKidMode(profileId: profileId, gate: gate)
    }
  }
#endif

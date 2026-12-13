#if DEBUG
  import Foundation
  import MWPCore
  import MWPKit
  import UIKit

  /// DEBUG launch arguments for screenshots and manual testing:
  /// - `-SeedProfiles`: adds Ivy 🐰 and Theo 🐻 when there are no profiles, and selects both.
  /// - `-SeedHistory`: gives them the mockup's listening history in the first collection
  ///   (stories 1–11 heard, story 12 part-way through).
  /// - `-SeedFavourites`: with `-SeedProfiles`, hearts some stories for Ivy and Theo (seven
  ///   different ones between them, so Home's Favourites row has a "See all").
  /// - `-StartScreen who|home|collection|nowplaying|stories|family`.
  /// - `-UITestFixture`: for UI tests. A fresh temporary store and the tiny `UITestContent`
  ///   library, Ivy and Theo created but nobody selected, and animations off.
  /// - `-SeedKinds <Name=kind,...>`: with `-UITestFixture`, sets who is a kid and who a grown-up,
  ///   for example `Ivy=kid,Theo=grownUp,Milo=kid`: the named listeners get that kind
  ///   (`kid` or `grownUp`; Ivy and Theo are kids otherwise), and a name that is not Ivy or
  ///   Theo is added as a new listener.
  /// - `-SeedKidModeRemoved`: with `-UITestFixture`, kid mode was on for a profile that no longer
  ///   exists (written before the selection is created, as a relaunch would find it), so
  ///   "Who's listening?" shows "The listener for kid mode was removed".
  /// - `-KidMode <name>`: starts in kid mode for the profile with that name (Ivy under
  ///   `-UITestFixture` or `-SeedProfiles`), as if a grown-up had started it from Family.
  /// - `-KidModeAskToLeave`: with `-KidMode`, the kid screen asks "Leave kid mode?" as soon as it
  ///   shows, as VoiceOver's "Leave kid mode" action does.
  /// - `-LowDiskSpace`: with `-UITestFixture`, the disk reads as nearly full (0.5 GB free of 8), so
  ///   "Keep the next stories ready" says "Not enough free space". Without it the fixture's disk
  ///   reads as roomy, whatever the machine running the tests has left.
  /// - `-NoAutoDownload`: with `-UITestFixture`, "Keep the next stories ready" starts switched off.
  /// - `-KidModeOneFingerHold`: with `-KidMode`, the lock corner takes a hold of ONE finger instead
  ///   of two (the same recognizer, hooks and gate), so the many UI tests that only need to leave
  ///   kid mode can use a plain `press(forDuration:)`. The two-finger hold itself is driven by
  ///   `MultiTouch` in the UI tests.
  /// - `-SimulateStoreFailure`: the first attempt to open the family store fails (Retry works).
  /// - `-PairLink <mwp://pair?…>`: opens Family → Connect with that link, as if it had been
  ///   opened from outside. Under `-UITestFixture` the grown-up check is skipped and Join is
  ///   tapped automatically (end-to-end tests), and Ivy and Theo start selected; "Connected"
  ///   stays up until `connect.done` is tapped. Otherwise the confirmation waits for a person.
  /// - `-SeedListen`: with `-UITestFixture`, Ivy has already heard story 3 ("The Sleepy Fox") on
  ///   this device (end-to-end sync: an existing listen must reach the server on pairing).
  /// - `-SeedPlace`: with `-UITestFixture`, Ivy is 12 s into story 2 ("The Quiet Pond"), so a
  ///   story opened from search can be seen to resume there.
  /// - `-NoProfiles`: with `-UITestFixture`, skips Ivy and Theo (first-run onboarding).
  /// - `-SearchQuery <text>`: starts with Home's search field holding `text` (screenshots).
  /// - `-ExpandDescription <episode id>`: that story's description starts expanded (screenshots).
  /// - `-FakeSpeech <words>`: voice search hears `words` (no microphone, permission or speech
  ///   model needed: UI tests and screenshots). `-FakeSpeechHold` keeps it listening (no
  ///   auto-stop) until the microphone is tapped; `-StartVoice` taps the microphone at launch.
  /// - `-FakeSpeechAlternatives <a|b>`: with `-FakeSpeech`, the fake recogniser also offers these
  ///   other readings (separated by `|`) before the final words.
  /// - `-ShowFirstRunJoin`: with `-UITestFixture`, the first-run "Join your family" start shows
  ///   (with `-NoProfiles`); without it the fixture skips the start, as if it had been put aside,
  ///   so the tests of what comes after it begin there.
  /// - `-FakeFamilies`: the sync service is in the app (`DebugFakeFamilies`): code `AAAAAA` joins
  ///   family A, `BBBBBB` family B (which has one listener, Milo, and refuses any change sent to
  ///   it, so a sync that ends "Synced just now" sent nothing). `-FakeFamilyAOffline`: family A
  ///   cannot be reached, so what the device queued stays queued. Link:
  ///   `mwp://pair?code=AAAAAA&api=http%3A%2F%2F127.0.0.1%3A9%2Fprod`.
  /// - `-SeedFamilyOwner`: with `-UITestFixture`, this device was in a family and was disconnected
  ///   (its data was cleared since): no credentials, but a recorded owner, so joining needs the
  ///   grown-up hold and a confirmation. Use with `-NoProfiles`.
  /// - `-OpenConnect`: opens "Connect this device" (screenshots).
  /// - `-GrownUp`: starts with the grown-up check passed (screenshots).
  /// - `-ShowAddDevice`: opens "Add a device" once this device is paired (screenshots).
  @MainActor enum DebugLaunch {
    struct SimulatedStoreFailure: Error {}
    private static var storeFailureSimulated = false

    static func simulateStoreFailureOnce() throws {
      guard ProcessInfo.processInfo.arguments.contains("-SimulateStoreFailure"),
        !storeFailureSimulated
      else { return }
      storeFailureSimulated = true
      throw SimulatedStoreFailure()
    }

    nonisolated static var isUITestFixture: Bool {
      ProcessInfo.processInfo.arguments.contains("-UITestFixture")
    }

    static var kidModeAsksToLeave: Bool {
      ProcessInfo.processInfo.arguments.contains("-KidModeAskToLeave")
    }

    /// How many fingers leaving kid mode takes: two, or one under `-KidModeOneFingerHold`.
    static var kidModeExitFingers: Int {
      ProcessInfo.processInfo.arguments.contains("-KidModeOneFingerHold")
        ? 1 : GrownUpHoldGesture.kidModeExitFingers
    }

    /// `-ShowFirstRunJoin`: see above.
    static var showsFirstRunJoin: Bool {
      ProcessInfo.processInfo.arguments.contains("-ShowFirstRunJoin")
    }

    /// `-SeedKidModeRemoved`: called before `ListenerSelection` reads its defaults.
    static func seedKidModeIfRequested(_ defaults: UserDefaults) {
      guard isUITestFixture, ProcessInfo.processInfo.arguments.contains("-SeedKidModeRemoved")
      else { return }
      defaults.set("missing-id", forKey: KidModeState.defaultsKey)
    }

    /// `-SeedFamilyOwner`: called before `FamilyOwnerStoring` is read.
    static func seedFamilyOwnerIfRequested(_ defaults: UserDefaults) {
      guard isUITestFixture, ProcessInfo.processInfo.arguments.contains("-SeedFamilyOwner")
      else { return }
      DefaultsFamilyOwner(defaults: defaults).save("family-a")
    }

    /// The disk the fixture pretends to have; nil outside `-UITestFixture`.
    static var fixtureVolumeSpace: VolumeSpace? {
      guard isUITestFixture else { return nil }
      let gb: Int64 = 1_000_000_000
      return ProcessInfo.processInfo.arguments.contains("-LowDiskSpace")
        ? VolumeSpace(available: gb / 2, total: 8 * gb)
        : VolumeSpace(available: 100 * gb, total: 200 * gb)
    }

    /// `-NoAutoDownload`: called before `AutoDownloader` reads its defaults.
    static func seedAutoDownloadIfRequested(_ defaults: UserDefaults) {
      guard isUITestFixture, ProcessInfo.processInfo.arguments.contains("-NoAutoDownload")
      else { return }
      defaults.set(false, forKey: AutoDownloader.enabledKey)
    }

    static func apply(to app: AppContainer) async {
      let args = ProcessInfo.processInfo.arguments
      if isUITestFixture, app.profiles.profiles.isEmpty, !args.contains("-NoProfiles") {
        UIView.setAnimationsEnabled(false)
        do {
          let ivy = try await app.profiles.create(
            name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
          let theo = try await app.profiles.create(
            name: "Theo", symbol: "🐻", colorHex: "#D5E6F7")
          if args.contains("-SeedListen") {
            // Like the recorder: the store row, mirrored in the outbox (so pairing uploads it).
            let listen = ListenEvent(
              id: UUID(), profileId: ivy.id, episodeId: "tests-s1-e03",
              completedAt: Date().addingTimeInterval(-3_600), deviceId: app.deviceId)
            try await app.store.insert(listen)
            try await app.outbox.append(.listen(listen))
          }
          if args.contains("-SeedPlace") {
            try await app.store.upsert(
              EpisodeProgress(
                profileId: ivy.id, episodeId: "tests-s1-e02", positionSec: 12,
                updatedAt: Date().addingTimeInterval(-3_600), deviceId: app.deviceId))
          }
          app.who.reconcile()
          // Pairing tests go straight to Family: both listening, so nothing asks who is.
          if pairLink != nil {
            for id in [ivy.id, theo.id] where !app.selection.selectedIds.contains(id) {
              app.selection.toggle(id)
            }
          }
        } catch {
          print("UITestFixture seeding failed: \(error)")
        }
      }
      if isUITestFixture, let i = args.firstIndex(of: "-SeedKinds"), i + 1 < args.count {
        await seedKinds(app, args[i + 1])
      }
      if args.contains("-SeedProfiles"), app.profiles.profiles.isEmpty {
        do {
          let ivy = try await app.profiles.create(name: "Ivy", symbol: "🐰", colorHex: "#F6D6E1")
          let theo = try await app.profiles.create(
            name: "Theo", symbol: "🐻", colorHex: "#D5E6F7")
          app.who.reconcile()
          for id in [ivy.id, theo.id] where !app.selection.selectedIds.contains(id) {
            app.selection.toggle(id)
          }
          if args.contains("-SeedHistory") { await seedHistory(app, ivy: ivy.id, theo: theo.id) }
          if args.contains("-SeedFavourites") {
            await seedFavourites(app, ivy: ivy.id, theo: theo.id)
          }
        } catch {
          print("SeedProfiles failed: \(error)")
        }
      }
      if let i = args.firstIndex(of: "-KidMode"), i + 1 < args.count {
        app.who.reconcile()
        if let kid = app.profiles.profiles.first(where: { $0.name == args[i + 1] && !$0.deleted }) {
          app.debugEnterKidMode(profileId: kid.id)
        } else {
          print("-KidMode: no listener named \(args[i + 1])")
        }
      }
      if let i = args.firstIndex(of: "-StartScreen"), i + 1 < args.count {
        app.startScreen = StartScreen(rawValue: args[i + 1])
      }
      if let i = args.firstIndex(of: "-SearchQuery"), i + 1 < args.count {
        app.search.query = args[i + 1]
      }
      if args.contains("-GrownUp") || (isUITestFixture && pairLink != nil) { app.debugUnlock() }
      if let pairLink {
        app.startScreen = .family
        app.openPairingURL(pairLink)
      } else if args.contains("-OpenConnect") {
        app.connectRequest = AppContainer.ConnectRequest()
      }
    }

    /// `-SeedKinds`: each `Name=kind` sets that listener's kind, or adds the listener.
    private static func seedKinds(_ app: AppContainer, _ spec: String) async {
      for (n, entry) in spec.split(separator: ",").enumerated() {
        let parts = entry.split(separator: "=").map(String.init)
        guard parts.count == 2,
          let kind = ListenerKind.offered.first(where: { $0.rawValue == parts[1] })
        else {
          print("-SeedKinds: expected Name=kid or Name=grownUp, got \(entry)")
          continue
        }
        do {
          if var existing = app.profiles.profiles.first(where: { $0.name == parts[0] }) {
            existing.kind = kind
            try await app.profiles.update(existing)
          } else {
            try await app.profiles.create(
              name: parts[0], symbol: AvatarCatalog.symbols[(n + 2) % AvatarCatalog.symbols.count],
              colorHex: AvatarCatalog.colors[(n + 2) % AvatarCatalog.colors.count], kind: kind)
          }
        } catch {
          print("-SeedKinds failed for \(entry): \(error)")
        }
      }
      app.who.reconcile()
    }

    /// The `-PairLink` argument, if any.
    static var pairLink: URL? {
      let args = ProcessInfo.processInfo.arguments
      guard let i = args.firstIndex(of: "-PairLink"), i + 1 < args.count else { return nil }
      return URL(string: args[i + 1])
    }

    private static var pairLinkAutoConfirmed = false

    /// Join is tapped automatically only for the `-PairLink` link under `-UITestFixture`, once.
    static func autoConfirmsPairing(_ url: URL) -> Bool {
      guard isUITestFixture, !pairLinkAutoConfirmed, url == pairLink else { return false }
      pairLinkAutoConfirmed = true
      return true
    }

    private static var addDeviceShown = false

    /// `-ShowAddDevice`: true once, when this device is paired and synced.
    static func takeShowAddDevice(status: SyncStatus) -> Bool {
      guard ProcessInfo.processInfo.arguments.contains("-ShowAddDevice"), !addDeviceShown,
        case .idle(let at?) = status, at.timeIntervalSinceNow > -600
      else { return false }
      addDeviceShown = true
      return true
    }

    /// The `-FakeSpeech` words, if any.
    static var fakeSpeech: String? {
      let args = ProcessInfo.processInfo.arguments
      guard let i = args.firstIndex(of: "-FakeSpeech"), i + 1 < args.count else { return nil }
      return args[i + 1]
    }

    /// The `-FakeSpeechAlternatives` readings, if any.
    static var fakeSpeechAlternatives: [String] {
      let args = ProcessInfo.processInfo.arguments
      guard let i = args.firstIndex(of: "-FakeSpeechAlternatives"), i + 1 < args.count else {
        return []
      }
      return args[i + 1].split(separator: "|").map(String.init)
    }

    /// `-FakeSpeechHold` never times out, so a screenshot can catch the listening screen.
    static var voiceTiming: VoiceSearchModel.Timing {
      var timing = VoiceSearchModel.Timing()
      if ProcessInfo.processInfo.arguments.contains("-FakeSpeechHold") {
        timing.silence = .seconds(3_600)
        timing.firstWords = .seconds(3_600)
        timing.maximum = .seconds(3_600)
      }
      return timing
    }

    static func applyStartScreen(to app: AppContainer) async {
      defer {
        if ProcessInfo.processInfo.arguments.contains("-StartVoice") {
          Task { await app.voice.toggle() }
        }
      }
      switch app.startScreen {
      case .who: app.needsWhoListening = true
      case .nowplaying:
        await loadContinueStory(app)
        app.showNowPlaying = true
      case .home, .collection:
        await loadContinueStory(app)  // the mockup shows the mini player on these
      default: break
      }
    }

    /// Loads the Continue story, paused, so the mini player and Now Playing have something.
    private static func loadContinueStory(_ app: AppContainer) async {
      guard let card = app.home.continueCard else { return }
      await app.play(card.episodeId)
      await app.engine.pause()
    }

    /// Hearts by story position in the library (several by both, the rest by one of them).
    private static func seedFavourites(_ app: AppContainer, ivy: String, theo: String) async {
      guard let index = app.catalog.index else { return }
      let all = index.collections.flatMap { c in
        index.seasons(inCollection: c.id).flatMap { index.episodes(inSeason: $0.id) }
      }
      let hearts: [Int: [String]] = [
        0: [ivy], 2: [ivy, theo], 5: [ivy], 7: [theo], 11: [ivy, theo], 14: [theo], 17: [ivy],
      ]
      for (i, who) in hearts where i < all.count {
        try? await app.favourites.set(true, episodeId: all[i].id, for: who)
      }
    }

    /// The mockup's history: listens per story (Ivy, Theo); story 12 is 38% in.
    private static func seedHistory(_ app: AppContainer, ivy: String, theo: String) async {
      guard let index = app.catalog.index, let collection = index.collections.first,
        let season = index.seasons(inCollection: collection.id).first
      else { return }
      let episodes = index.episodes(inSeason: season.id)
      let heard: [Int: (Int, Int)] = [
        0: (3, 4), 1: (3, 3), 2: (2, 3), 3: (2, 2), 5: (1, 2), 10: (1, 1), 20: (2, 3), 21: (2, 2),
      ]
      let now = Date()
      let store = app.store
      for (i, episode) in episodes.enumerated() {
        let (a, b) = heard[i] ?? (i < 11 ? (1, 1) : (0, 0))
        for (profile, count) in [(ivy, a), (theo, b)] {
          for _ in 0..<count {
            try? await store.insert(
              ListenEvent(
                id: UUID(), profileId: profile, episodeId: episode.id,
                completedAt: now.addingTimeInterval(-86_400), deviceId: app.deviceId))
          }
        }
        if i == 11 {
          for profile in [ivy, theo] {
            try? await store.upsert(
              EpisodeProgress(
                profileId: profile, episodeId: episode.id,
                positionSec: episode.durationSec * 0.38, updatedAt: now, deviceId: app.deviceId))
            try? await store.upsert(
              ProfileState(
                profileId: profile, lastEpisodeId: episode.id, updatedAt: now,
                deviceId: app.deviceId))
          }
        }
      }
    }
  }
#endif

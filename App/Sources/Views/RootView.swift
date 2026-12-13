import MWPCore
import MWPKit
import SwiftUI

/// Launch flow: kid mode on → the kid screen; no profiles → "Join your family" (an unpaired device,
/// until put aside), then "Add the first listener"; nobody
/// selected on this device → "Who's listening?"; otherwise the main tabs (iPhone) or sidebar (iPad).
struct RootView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    ZStack {
      palette.bg.ignoresSafeArea()
      if !app.isReady {
        Color.clear
      } else if app.selection.kidMode.isOn {
        // Before onboarding and "Who's listening?": a child is never asked, or shown the
        // grown-ups' screens, even when the profiles could not be read (the kid screen then falls
        // back to the first story). Kid mode ends itself once profiles load without its listener.
        KidModeView()
          .transition(.opacity)
      } else if app.profiles.profiles.isEmpty {
        if app.showsJoinYourFamily {
          JoinYourFamilyView()
            .transition(.opacity)
        } else {
          OnboardingView()
            .transition(.opacity)
        }
      } else if app.needsWhoListening {
        WhoListeningView {
          withAnimation(.easeInOut(duration: 0.35)) { app.needsWhoListening = false }
        }
        .transition(.opacity)
      } else {
        MainView(start: MainView.Start(app))
          .transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.35), value: app.isReady)
    .animation(.easeInOut(duration: 0.35), value: app.profiles.profiles.isEmpty)
    .animation(.easeInOut(duration: 0.35), value: app.selection.kidMode.isOn)
    .tint(palette.ink)
    // Connect lives here, not in a tab or onboarding, so "Connected" stays up when pairing
    // brings in profiles and onboarding gives way to the main tabs.
    .sheet(item: Bindable(app).connectRequest) { request in
      ConnectDeviceView(initialURL: request.url)
    }
    .onChange(of: app.pendingPairingURL) { takeOnboardingLink() }
    .onChange(of: app.isPairing) { takeOnboardingLink() }
    .onChange(of: app.sync.status) { takeOnboardingLink() }
    .onChange(of: app.isReady) { takeOnboardingLink() }
    .onAppear(perform: takeOnboardingLink)
    .task { await app.start() }
    .onChange(of: app.selection.selectedIds) { app.selectionDidChange() }
    .onChange(of: app.engine.current?.id) { Task { await app.refreshModels() } }
    .onChange(of: app.engine.isPlaying) { Task { await app.refreshModels() } }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        app.didBecomeActive()
        app.cast.noteAppForegrounded()
      }
      if phase == .background { app.cast.noteAppBackgrounded() }
    }
    // The volume popup for the speaker only shows while the app is in front.
    .onChange(of: scenePhase, initial: true) { _, phase in
      app.castVolume.isForeground = phase == .active
      // In the background no view shows the place: the player's ticks stop re-rendering them
      // (battery, #116).
      app.engine.livePosition = phase != .background
    }
  }
}

extension RootView {
  /// During onboarding there is no grown-up check to pass, so a pairing link opens Connect
  /// directly, but only on a never-paired device. On a paired one it waits for Family's check.
  private func takeOnboardingLink() {
    guard app.isReady, app.profiles.profiles.isEmpty, let url = app.pendingPairingURL,
      !app.isPairing, app.connectRequest == nil, app.mayConnectWithoutGrownUpCheck
    else { return }
    app.pendingPairingURL = nil
    app.connectRequest = AppContainer.ConnectRequest(url: url)
  }
}

/// First run: "Add the first listener".
struct OnboardingView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Add the first listener")
          .font(.serif(34, .largeTitle))
          .foregroundStyle(palette.ink)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)
        Text("Everyone gets their own animal, so their places and story counts stay theirs.")
          .font(.sans(17))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.horizontal, 24)
      .padding(.top, 18)
      .frame(maxWidth: 560, alignment: .leading)
      .frame(maxWidth: .infinity)
      ProfileEditorView(mode: .add, inline: true) { created in
        if let created, !app.who.isSelected(created.id) { app.who.toggle(created.id) }
        app.needsWhoListening = false
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        // A new phone in a family that already uses the app joins instead of starting over.
        // Before this device was ever in a family. One that was (and still holds that family's
        // data) gets the grown-up hold first: joining another family clears that data.
        if app.sync.status == .notConnected {
          if app.mayConnectWithoutGrownUpCheck {
            connectLink
          } else if app.holdsFamilyData {
            guardedConnect
          }
        }
      }
    }
    .background(palette.bg.ignoresSafeArea())
  }

  /// The grown-up check, then Connect: for a device that holds a family's data.
  private var guardedConnect: some View {
    TimelineView(.periodic(from: .now, by: 10)) { _ in
      VStack(spacing: 0) {
        GrownUpCard(gate: Bindable(app).familyGate)
          .padding(.horizontal, 24)
          .padding(.bottom, 8)
        if app.familyGate.isUnlocked() { connectLink }
      }
    }
    .background(palette.bg)
    .grownUpHold(
      Bindable(app).familyGate,
      copy: GrownUpCopy(
        lockedHint:
          "Press and hold here for \(GrownUpGate.spoken(app.familyGate.holdDuration)) to "
          + "connect this device to a family.",
        unlockedHint: "Locks again after \(GrownUpGate.spoken(app.familyGate.unlockWindow)).",
        confirmMessage: "Only a grown-up should do this."))
  }

  private var connectLink: some View {
    Button {
      app.connectRequest = AppContainer.ConnectRequest()
    } label: {
      Text("Already using \(Brand.displayName) on another phone? **Connect this device**")
        .font(.sans(16))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 56)
        .padding(.horizontal, 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(RowButtonStyle())
    .background(palette.bg)
    .accessibilityIdentifier("onboarding.connect")
  }
}

/// Tabs on iPhone, a sidebar on iPad. One mini player: the tab bar's bottom accessory on
/// iPhone, an inset under the detail column on iPad (only one of the two is ever on screen,
/// so it is the Now Playing zoom's only source).
struct MainView: View {
  /// Where the main view opens, decided before its first render (no flash of Home).
  struct Start {
    var section: Section = .home
    var paths: [Section: NavigationPath] = [:]

    @MainActor init(_ app: AppContainer) {
      // A pairing link goes to Family, where the grown-up check guards Connect.
      if app.pendingPairingURL != nil {
        section = .family
        return
      }
      switch app.startScreen {
      case .stories: section = .stories
      case .family: section = .family
      case .collection:
        if let id = app.catalog.index?.collections.first?.id {
          var path = NavigationPath()
          path.append(CollectionRoute(id: id))
          paths[.home] = path
        }
      default: break
      }
    }
  }

  enum Section: String, CaseIterable, Identifiable {
    case home = "Home"
    case stories = "Stories"
    case family = "Family"
    var id: String { rawValue }
    var symbol: String {
      switch self {
      case .home: "house.fill"
      case .stories: "books.vertical.fill"
      case .family: "person.2.fill"
      }
    }
  }

  @Environment(AppContainer.self) private var app
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.palette) private var palette
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var section: Section
  @State private var paths: [Section: NavigationPath]
  /// The iPad's sidebar, which the user can hide on a pushed screen (the system's button in its
  /// navigation bar). The root screens keep an empty one on iPad for the same button.
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  /// Where the sidebar column ends, in the split view's coordinates, and whether the sidebar is
  /// in the window at all. The sidebar's geometry does not report when it goes away (the system
  /// collapses it in a narrow window), but it does leave and enter the window, so `sidebarShown`
  /// is what says whether `sidebarEdge` still holds. Shown beside the detail column or over
  /// it (an overlay, in a narrow window), the card sits to the right of it.
  @State private var sidebarEdge: CGFloat?
  @State private var sidebarShown = false
  /// The mini player card's height with its bottom padding: what the screens leave clear.
  @State private var cardHeight: CGFloat = 0
  private static let splitSpace = "main.split"
  @Namespace private var playerNamespace

  init(start: Start) {
    _section = State(initialValue: start.section)
    _paths = State(initialValue: start.paths)
  }

  var body: some View {
    @Bindable var app = app
    Group {
      if sizeClass == .regular {
        splitView
      } else {
        tabView
      }
    }
    .sheet(isPresented: $app.showNowPlaying) {
      NowPlayingView()
        .modifier(NowPlayingZoom(namespace: playerNamespace))
        .presentationDragIndicator(.visible)
        .presentationBackground(palette.bg)
    }
    .engineNotice()
    .onChange(of: app.pendingPairingURL) { _, url in
      // A pairing link goes to Family, where the grown-up check guards Connect.
      if url != nil { section = .family }
    }
    .onChange(of: app.collectionRequest, initial: true) { _, request in
      guard let request else { return }
      app.collectionRequest = nil
      show(request.place)
    }
  }

  /// "Go to Season": the collection in Home's stack (Home also opens collections, and is where
  /// the app starts in one; the stack is replaced, so Back goes to Home). On iPad it also
  /// selects Home in the sidebar. The season and story are asked of the collection's model
  /// once, here, so coming back to the screen later (another tab, the sidebar) doesn't repeat it.
  private func show(_ place: StoryPlace) {
    app.collectionModel(place.collectionId).show(season: place.seasonId, episode: place.episodeId)
    paths[.home] = NavigationPath([CollectionRoute(id: place.collectionId)])
    section = .home
  }

  private var tabView: some View {
    TabView(selection: $section) {
      ForEach(Section.allCases) { s in
        Tab(s.rawValue, systemImage: s.symbol, value: s) {
          stack(for: s)
        }
      }
    }
    .tabViewBottomAccessory(isEnabled: app.nowPlaying.hasStory) {
      MiniPlayerView(namespace: playerNamespace, style: .accessory)
    }
    .tint(palette.ink)
  }

  private var splitView: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      List(Section.allCases, selection: Binding($section)) { s in
        Label(s.rawValue, systemImage: s.symbol)
          .font(.sans(17, .semibold))
          .tag(s)
      }
      .navigationTitle(Brand.displayName)
      .scrollContentBackground(.hidden)
      .background(palette.surface2.ignoresSafeArea())
      .onGeometryChange(for: CGFloat.self) {
        $0.frame(in: .named(Self.splitSpace)).maxX
      } action: {
        sidebarEdge = max(0, $0)
      }
      .onAppear { sidebarShown = true }
      .onDisappear { sidebarShown = false }
    } detail: {
      stack(for: section)
        .id(section)
    }
    .coordinateSpace(.named(Self.splitSpace))
    // On the split view, not on the detail column: a screen pushed in the detail column is
    // hosted by the split view's own navigation controller, outside anything the column's
    // content declares, so a card there is lost under every pushed screen. Here it is one card
    // (and one Now Playing zoom source) for every screen of every section.
    // An overlay, not a safe-area inset: no screen under it gets an inset for it here (checked
    // with a probe on Home, Stories and a pushed collection), so each screen makes room itself
    // from `miniPlayerClearance`.
    .overlay(alignment: .bottom) {
      if app.nowPlaying.hasStory {
        MiniPlayerView(namespace: playerNamespace, style: .card)
          .padding(.horizontal, 12)
          .padding(.bottom, 8)
          .frame(maxWidth: 640)
          .frame(maxWidth: .infinity)
          // Centred under the detail column, not across the sidebar too.
          .padding(.leading, detailColumnStart)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
          .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
      }
    }
    .environment(\.miniPlayerClearance, app.nowPlaying.hasStory ? cardHeight : 0)
    .animation(
      reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.85),
      value: app.nowPlaying.hasStory)
    .tint(palette.ink)
  }

  /// Where the card's column starts: just right of the sidebar while it is in the window (beside
  /// the detail column or over it), else the window's edge.
  private var detailColumnStart: CGFloat {
    sidebarShown && columnVisibility != .detailOnly ? sidebarEdge ?? 0 : 0
  }

  private func stack(for s: Section) -> some View {
    NavigationStack(path: binding(for: s)) {
      Group {
        switch s {
        case .home: HomeView()
        case .stories: StoriesView()
        case .family: FamilyView()
        }
      }
      .navigationDestination(for: CollectionRoute.self) { route in
        CollectionView(collectionId: route.id)
      }
      .navigationDestination(for: FavouritesRoute.self) { _ in FavouritesListView() }
    }
  }

  private func binding(for s: Section) -> Binding<NavigationPath> {
    Binding(get: { paths[s] ?? NavigationPath() }, set: { paths[s] = $0 })
  }
}

/// The family store couldn't be opened: nothing works without it, so the app stops here rather
/// than keep everyone's places in memory and lose them.
struct StoreErrorView: View {
  var retry: () -> Void
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 28) {
      Text("Your stories' places couldn't be opened. Restart the app; if this keeps happening, reinstall.")
        .font(.sans(20, .semibold, .title3))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("storeError.message")
      Button(action: retry) {
        Text("Retry")
          .font(.sans(20, .bold, .title3))
          .foregroundStyle(palette.surface)
          .frame(maxWidth: .infinity, minHeight: 64)
          .background(Capsule().fill(palette.ink))
          .contentShape(Capsule())
      }
      .buttonStyle(SquishButtonStyle())
      .accessibilityIdentifier("storeError.retry")
    }
    .padding(.horizontal, 32)
    .frame(maxWidth: 560)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.bg.ignoresSafeArea())
  }
}

import MWPCore
import MWPKit
import SwiftUI

/// Launch flow: no profiles → "Add the first listener"; nobody selected on this device →
/// "Who's listening?"; otherwise the main tabs (iPhone) or sidebar (iPad).
struct RootView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    ZStack {
      palette.bg.ignoresSafeArea()
      if !app.isReady {
        Color.clear
      } else if app.profiles.profiles.isEmpty {
        OnboardingView()
          .transition(.opacity)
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
      if phase == .active { app.didBecomeActive() }
    }
    // The volume popup for the speaker only shows while the app is in front.
    .onChange(of: scenePhase, initial: true) { _, phase in
      app.castVolume.isForeground = phase == .active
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
        // Only before this device was ever paired: otherwise Connect is behind Family's check.
        if app.sync.status == .notConnected, app.mayConnectWithoutGrownUpCheck {
          connectLink
        }
      }
    }
    .background(palette.bg.ignoresSafeArea())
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
  /// The banner's text, with the engine's error count so a repeated message shows again.
  @State private var notice: Notice?
  private struct Notice: Equatable {
    var text: String
    var count: Int
  }
  /// The iPad's sidebar, which the user can hide on a pushed screen (the system's button in its
  /// navigation bar); a root screen has none, so it carries its own (`showSidebarButton`).
  @State private var columnVisibility = NavigationSplitViewVisibility.all
  /// Where the sidebar column ends, in the split view's coordinates. Measured on the sidebar
  /// itself, which stays laid out under pushed screens, but it does not report when the sidebar
  /// goes away, so it is only trusted while `columnVisibility` says the sidebar is there and a
  /// screen is pushed.
  @State private var sidebarEdge: CGFloat?
  /// Where the detail column starts. Measured on the detail's root screen, so it is only
  /// current while that is showing (it does not report under a pushed screen). Unlike the
  /// binding it also sees the system hiding the sidebar when the window is narrow.
  @State private var detailEdge: CGFloat?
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
    .overlay(alignment: .top) {
      if let notice {
        NoticeBanner(text: notice.text)
          .padding(.horizontal, 20)
          .padding(.top, 8)
          .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
          .onTapGesture { self.notice = nil }
          .accessibilityAddTraits(.isStaticText)
      }
    }
    .onChange(of: app.engine.errorCount) { _, count in
      guard let error = app.engine.lastError else { return }
      withAnimation { notice = Notice(text: error, count: count) }
      AccessibilityNotification.Announcement(error).post()
    }
    .onChange(of: app.engine.lastError) { _, error in
      if error == nil { withAnimation { notice = nil } }  // a story started
    }
    .task(id: notice) {
      guard notice != nil else { return }
      try? await Task.sleep(for: .seconds(4))
      withAnimation { notice = nil }
    }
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
    } detail: {
      stack(for: section)
        .id(section)
        .onGeometryChange(for: CGFloat.self) {
          $0.frame(in: .named(Self.splitSpace)).minX
        } action: {
          detailEdge = max(0, $0)
        }
    }
    .coordinateSpace(.named(Self.splitSpace))
    .overlay(alignment: .topLeading) { showSidebarButton }
    // On the split view, not on the detail column: a screen pushed in the detail column is
    // hosted by the split view's own navigation controller, outside anything the column's
    // content declares, so an inset there is lost under every pushed screen. Here it is one
    // card for every screen of every section, and it insets all their scroll views.
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if app.nowPlaying.hasStory {
        MiniPlayerView(namespace: playerNamespace, style: .card)
          .padding(.horizontal, 12)
          .padding(.bottom, 8)
          .frame(maxWidth: 640)
          .frame(maxWidth: .infinity)
          // Centred under the detail column, not across the sidebar too.
          .padding(.leading, detailColumnStart)
          .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(
      reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.85),
      value: app.nowPlaying.hasStory)
    .tint(palette.ink)
  }

  private var atRoot: Bool { paths[section]?.isEmpty ?? true }

  /// Where the detail column starts, so the card can be centred under it and not the sidebar.
  private var detailColumnStart: CGFloat {
    if atRoot { return detailEdge ?? 0 }
    return columnVisibility == .detailOnly ? 0 : sidebarEdge ?? 0
  }

  /// A root screen with no sidebar beside it.
  private var rootLacksSidebar: Bool {
    guard atRoot else { return false }
    return columnVisibility == .detailOnly || (detailEdge ?? 1) < 1
  }

  /// The way back to the sidebar on a root screen. Home, Stories and Family hide the navigation
  /// bar, and with it the system's Show Sidebar button, so while the sidebar is away (it can be
  /// hidden from its own bar, or the window can be too narrow for it) they get this one.
  /// A pushed screen keeps the system's. Not shown before the detail column has been measured.
  /// (An overlay sidebar, when the window is narrow, is dismissed by the system with a tap
  /// outside it.)
  @ViewBuilder private var showSidebarButton: some View {
    if rootLacksSidebar {
      Button {
        withAnimation { columnVisibility = .all }
      } label: {
        Image(systemName: "sidebar.leading")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(palette.ink)
          .frame(width: 44, height: 44)
          .background(Circle().fill(palette.surface))
          .overlay(Circle().strokeBorder(palette.ink.opacity(0.12)))
          .contentShape(Circle())
      }
      .buttonStyle(SquishButtonStyle())
      .padding(.leading, 16)
      .padding(.top, 8)
      .accessibilityLabel("Show sidebar")
      .accessibilityIdentifier("sidebar.show")
      .transition(.opacity)
    }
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

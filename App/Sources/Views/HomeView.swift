import MWPCore
import MWPKit
import SwiftUI

/// Where a collection card or story opens.
struct CollectionRoute: Hashable {
  let id: String
}

/// Home: greeting and listeners, the arched Continue card, Up next, Favourites, Collections,
/// Heard the most.
struct HomeView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.scenePhase) private var scenePhase
  @State private var greetingTick = 0
  @State private var choosingListeners = false

  @FocusState private var searchFocused: Bool

  var body: some View {
    @Bindable var search = app.search
    let home = app.home
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        header(home)
          .padding(.top, 6)
          .padding(.bottom, 12)

        // In the page, under the greeting: the field stays put while the sections below it
        // give way to the results (so typing never loses focus).
        StorySearchField(text: $search.query, focused: $searchFocused)
        VoiceStatus()

        if search.isSearching {
          SearchResults(dismissKeyboard: { searchFocused = false })
        } else {
          library(home)
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 24)
      .frame(maxWidth: 720)
      .frame(maxWidth: .infinity)
    }
    .clearsMiniPlayer()
    .scrollDismissesKeyboard(.interactively)
    .background(palette.bg.ignoresSafeArea())
    .rootNavigationBar()
    .refreshable {
      await app.reloadCatalog()
      await app.refreshModels()
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active: greetingTick += 1
      // Only a real background: the permission alerts make the scene inactive while asking.
      case .background: Task { await app.voice.cancel() }
      default: break
      }
    }
    // Leaving Home (another tab, a pushed screen) puts the microphone away.
    .onDisappear { Task { await app.voice.cancel() } }
    .announcesVoiceSearch(app)
    .sheet(isPresented: $choosingListeners) {
      WhoListeningView { choosingListeners = false }
        .presentationDragIndicator(.visible)
    }
  }

  /// The normal screen below the field: Continue, Up next, Favourites, Collections, Heard the most.
  @ViewBuilder private func library(_ home: HomeModel) -> some View {
    Group {
      if let card = home.continueCard {
        ContinueCardView(card: card, accentHex: accent(forEpisode: card.episodeId))
      } else if let first = firstStory(home) {
        ContinueCardView(card: first, accentHex: accent(forEpisode: first.episodeId))
      }
    }
    .padding(.top, 16)

    StartBedtimeControls()

    if !home.upNext.isEmpty {
      SectionHeader(title: "Up next", caption: home.upNextCaption)
      StoryRowScroller(tiles: home.upNext)
    }

    let favourites = home.favourites
    if !favourites.isEmpty {
      FavouritesHeader(count: favourites.count, names: home.listenerNames)
      PlayFavouritesControls(identifierPrefix: "home.favourites")
      StoryRowScroller(
        tiles: Array(favourites.prefix(HomeModel.maxFavouritesShown)),
        identifierPrefix: "home.favourites.tile")
    }

    if !home.collections.isEmpty {
      SectionHeader(title: "Collections", caption: "\(home.collections.count)")
      CollectionGrid(tiles: home.collections)
    }

    if !home.heardMost.isEmpty {
      SectionHeader(title: "Heard the most", caption: "by \(home.listenerNames)")
      StoryRowScroller(tiles: home.heardMost)
    }

    if let error = app.catalog.lastError, home.collections.isEmpty {
      NoticeBanner(text: error)
        .padding(.top, 40)
        .frame(maxWidth: .infinity)
    }
  }

  private func header(_ home: HomeModel) -> some View {
    HStack(alignment: .center, spacing: 12) {
      // Re-evaluated every minute while Home is on screen, and when the app becomes active.
      TimelineView(.everyMinute) { _ in
        let names = home.listenerNames
        Text(names.isEmpty ? home.greetingPrefix : "\(home.greetingPrefix),\n\(names)")
          .font(.serif(26, .title))
          .foregroundStyle(palette.ink)
          .lineSpacing(2)
          .fixedSize(horizontal: false, vertical: true)
          .id(greetingTick)
          .accessibilityAddTraits(.isHeader)
      }
      Spacer(minLength: 8)
      Button {
        choosingListeners = true
      } label: {
        AvatarStack(
          avatars: home.currentProfiles.map { ($0.id, $0.avatar.symbol, $0.avatar.colorHex) },
          size: 34
        )
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(SquishButtonStyle(scale: 0.92))
      .accessibilityLabel("Who's listening: \(home.listenerNames)")
      .accessibilityHint("Change who's listening")
    }
  }

  /// With no history yet, invite them to the very first story (the one Start bedtime plays:
  /// `HomeModel.firstStoryId`).
  private func firstStory(_ home: HomeModel) -> ContinueCard? {
    guard let index = app.catalog.index, let id = home.firstStoryId, let episode = index.episode(id),
      let season = index.season(episode.seasonId),
      let collection = index.collection(season.collectionId)
    else { return nil }
    let name = collection.subtitle.flatMap { $0.isEmpty ? nil : $0 } ?? collection.title
    let art = [episode.artwork, season.artwork, collection.artwork].compactMap { $0 }.first
    return ContinueCard(
      episodeId: episode.id, title: episode.title,
      subtitle: "\(name), season \(season.number), story \(episode.number)",
      remainingText: StoryText.shortDuration(episode.durationSec), position: 0,
      artworkURL: app.catalog.artworkURL(art))
  }

  private func accent(forEpisode id: String) -> String? {
    app.catalog.index?.collection(forEpisode: id)?.accentColor
  }
}

// MARK: - Continue card

private struct ContinueCardView: View {
  let card: ContinueCard
  let accentHex: String?
  @Environment(AppContainer.self) private var app
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.palette) private var palette

  private var isThisPlaying: Bool {
    app.engine.current?.id == card.episodeId && app.engine.isPlaying
  }

  /// Live progress while this story is loaded, else the saved place.
  private var progress: Double {
    guard let ep = app.catalog.index?.episode(card.episodeId), ep.durationSec > 0 else { return 0 }
    let position = app.engine.current?.id == card.episodeId ? app.engine.position : card.position
    return min(1, max(0, position / ep.durationSec))
  }

  var body: some View {
    LanternWindow(shadowRadius: 20, shadowY: 16) {
      VStack(spacing: 0) {
        CoverArtView(url: card.artworkURL, accentHex: accentHex)
          .aspectRatio(1 / 0.86, contentMode: .fit)
          .frame(maxWidth: .infinity)
        HStack(alignment: .center, spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            Text(card.title)
              .font(.serif(22, .title2))
              .foregroundStyle(palette.ink)
              .fixedSize(horizontal: false, vertical: true)
            Text(subtitle)
              .font(.sans(14, .regular, .subheadline))
              .foregroundStyle(palette.inkSoft)
              .fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityElement(children: .combine)
          FireflyPlayButton(
            isPlaying: isThisPlaying, progress: progress, size: 64,
            label: isThisPlaying ? "Pause \(card.title)" : "Continue \(card.title)",
            identifier: "home.continue.play"
          ) {
            Task { await app.playOrToggle(card.episodeId) }
          }
          .padding(-8)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .background(palette.surface)
      }
    }
    .onTapGesture { Task { await app.playOrToggle(card.episodeId) } }
    // Wide layouts: a narrower window keeps the arch whole and its art at most ~380 pt tall.
    .frame(maxWidth: sizeClass == .regular ? 440 : 520)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var subtitle: String {
    guard let left = card.remainingText else { return card.subtitle }
    return "\(card.subtitle). \(left)"
  }
}

// MARK: - Rows and grids

/// A horizontal row of small story tiles (Up next, Favourites, Heard the most). Tapping plays.
struct StoryRowScroller: View {
  let tiles: [StoryTile]
  /// When set, each tile gets the accessibility identifier "<prefix>.<story id>".
  var identifierPrefix: String?
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      LazyHStack(alignment: .top, spacing: 14) {
        ForEach(tiles) { tile in
          Button {
            Task { await app.play(tile.id) }
          } label: {
            VStack(alignment: .leading, spacing: 0) {
              CoverArtView(
                url: tile.artworkURL,
                accentHex: app.catalog.index?.collection(forEpisode: tile.id)?.accentColor
              )
              .frame(width: 128, height: 128)
              .clipShape(RoundedRectangle(cornerRadius: 22))
              Text(tile.title)
                .font(.sans(15, .semibold, .subheadline))
                .foregroundStyle(palette.ink)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .padding(.top, 8)
              Text(tile.detail)
                .font(.sans(13, .regular, .footnote))
                .foregroundStyle(palette.inkSoft)
                .padding(.top, 2)
            }
            .frame(width: 128, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(SquishButtonStyle())
          .accessibilityElement(children: .combine)
          .accessibilityLabel("\(tile.title), \(tile.detail)")
          .accessibilityHint("Plays this story")
          .modifier(OptionalIdentifier(identifier: identifierPrefix.map { "\($0).\(tile.id)" }))
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 4)
    }
    .padding(.horizontal, -20)
    .scrollClipDisabled()
  }
}

/// "Favourites" with "See all" once there are more tiles than the row shows, else who they are for.
private struct FavouritesHeader: View {
  let count: Int
  let names: String
  @Environment(\.palette) private var palette

  private var hasMore: Bool { count > HomeModel.maxFavouritesShown }

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text("Favourites")
        .font(.serif(20, .title3))
        .foregroundStyle(palette.ink)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("home.favourites.header")
      Spacer(minLength: 12)
      if hasMore {
        NavigationLink(value: FavouritesRoute()) {
          Text("See all \(count)")
            .font(.sans(14, .semibold, .subheadline))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("See all \(count) favourites")
        .accessibilityIdentifier("home.favourites.seeAll")
      } else if !names.isEmpty {
        Text("for \(names)")
          .font(.sans(14, .regular, .subheadline))
          .foregroundStyle(palette.inkSoft)
      }
    }
    // The link is 44 pt tall, so it takes the padding the caption's line would have.
    .padding(.top, hasMore ? 14 : 26)
    .padding(.bottom, hasMore ? 0 : 12)
  }
}

/// Collections as large art cards, two across on iPhone (more on wider screens).
struct CollectionGrid: View {
  let tiles: [CollectionTile]
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 14)], spacing: 14)
    {
      ForEach(tiles) { tile in
        NavigationLink(value: CollectionRoute(id: tile.id)) {
          VStack(alignment: .leading, spacing: 0) {
            CoverArtView(
              url: tile.artworkURL, accentHex: app.catalog.index?.collection(tile.id)?.accentColor
            )
            .aspectRatio(1, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
              Text(tile.title)
                .font(.sans(15, .bold, .subheadline))
                .foregroundStyle(palette.ink)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
              Text(tile.detail)
                .font(.sans(13, .regular, .footnote))
                .foregroundStyle(palette.inkSoft)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 12)
          }
          .frame(maxHeight: .infinity, alignment: .top)
          .background(palette.surface)
          .clipShape(RoundedRectangle(cornerRadius: 24))
          .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(tile.title), \(tile.detail)")
      }
    }
  }
}

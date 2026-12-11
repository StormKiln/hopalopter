import CarPlay
import MWPKit
import Observation
import SwiftUI
import UIKit

/// The CarPlay screens: a tab bar with Continue, Stories and Listeners, built from
/// `CarPlayModel` (which makes the decisions; this file only maps it to templates).
///
/// Depth is at most root + 2: Stories → a collection's seasons → a season's stories (a
/// collection with one season skips the seasons list), or Search → its results list, and Now
/// Playing is pushed from the root (anything already pushed is popped first), so it is never
/// deeper than root + 1. Now Playing's album/artist button also pops to the root and pushes the
/// loaded story's collection like the drill-down does (its seasons, then the season's stories),
/// so that is root + 2 too. `CarPlayModel.maxTemplateDepth` is the audio limit (5, root
/// included); a push that would pass it, or that CarPlay refuses, shows the stories in place of
/// the list it was tapped in. Lists follow the model through observation and are updated in
/// place, never re-pushed; a change that only moves the playing indicator touches just that
/// flag.
///
/// The Listeners tab is a listener chooser (like the phone's "Who's listening?"): while it is
/// shown, toggles wait and are applied once when it is left, so picking never stops the story.
@MainActor final class CarPlayTemplates: NSObject {
  private let container: AppContainer
  private let interface: CPInterfaceController
  private var model: CarPlayModel { container.carPlay }

  private let continueList: CPListTemplate
  private let storiesList: CPListTemplate
  private let listenersList: CPListTemplate
  private let tabBar: CPTabBarTemplate
  /// The lists pushed above the tabs, bottom first (Stories → seasons → stories).
  private var openLists: [(level: CarPlayLevel, template: CPListTemplate)] = []
  /// Counts navigations (a collection or season opened, the stack emptied for Now Playing or
  /// Listeners). An open that was started before another one finds the count moved on after its
  /// reads and pops, and gives up, so a slow open never lands on top of a later one.
  private var navigation = 0
  private var connected = false
  /// The Listeners tab holds the car's listener-choosing token.
  private var choosingListeners = false
  /// "Search" in Stories: the keyboard, when the car is parked (CarPlaySearch.swift).
  private lazy var search = CarPlaySearchController(
    container: container, interface: interface,
    onPick: { [weak self] id in await self?.storyTapped(id) },
    willOpen: { [weak self] in _ = self?.beginNavigation() })

  /// What each list last showed (playing flags cleared), to update in place when only the
  /// playing indicator moved.
  private var shownContinue: [CarPlaySection]?
  private var shownCollections: [CarPlaySection]?
  private var shownListeners: ([CarPlayListenerRow], String)?
  /// The story last seen loaded: Home reloads when it changes (the phone's RootView does this
  /// too, but CarPlay can run with no phone window at all).
  private var lastStoryId: String?
  private var lastModelsVersion = -1
  private var lastSelection: [String] = []

  /// Artwork drawn for the car's display at list size, by URL; loads in flight; avatars.
  private var thumbnails: [URL: UIImage] = [:]
  private var loading: [URL: Task<UIImage?, Never>] = [:]
  private var avatars: [String: UIImage] = [:]

  init(container: AppContainer, interface: CPInterfaceController) {
    self.container = container
    self.interface = interface
    continueList = Self.list(
      tab: "Continue", symbol: "play.circle", empty: CarPlayModel.continueEmpty)
    storiesList = Self.list(
      tab: "Stories", symbol: "books.vertical", empty: CarPlayModel.storiesEmpty)
    listenersList = Self.list(
      tab: "Listeners", symbol: "person.2", empty: CarPlayModel.listenersEmpty)
    tabBar = CPTabBarTemplate(templates: [continueList, storiesList, listenersList])
    // Siri's row ("Ask Siri to play a story") while the car limits the keyboard (driving).
    storiesList.assistantCellConfiguration = CPAssistantCellConfiguration(
      position: .top, visibility: .whileLimitedUIActive, assistantAction: .playMedia)
    super.init()
    tabBar.delegate = self
    interface.delegate = self
  }

  private static func list(tab: String, symbol: String, empty: CarPlayEmptyState)
    -> CPListTemplate
  {
    let list = CPListTemplate(title: tab, sections: [])
    list.tabTitle = tab
    list.tabImage = UIImage(systemName: symbol)
    list.emptyViewTitleVariants = [empty.title]
    list.emptyViewSubtitleVariants = [empty.subtitle]
    return list
  }

  /// The family store didn't open: one empty list pointing at the phone. It stays until CarPlay
  /// reconnects (Retry on the phone doesn't refresh it; see docs/testing/carplay.md).
  static func showUnavailable(on interface: CPInterfaceController) {
    let list = CPListTemplate(title: "Magic Woods", sections: [])
    list.emptyViewTitleVariants = ["Open Magic Woods on your phone"]
    list.emptyViewSubtitleVariants = ["It needs a moment there first."]
    interface.setRootTemplate(list, animated: false, completion: nil)
  }

  // MARK: Lifecycle

  func connect() {
    connected = true
    model.limits = CarPlayLimits(
      maxItems: CPListTemplate.maximumItemCount, maxSections: CPListTemplate.maximumSectionCount)
    interface.setRootTemplate(tabBar, animated: false, completion: nil)
    // What Siri's requests may ask of these screens (see SiriPlayback).
    container.carPlayActions = AppContainer.CarPlayActions(
      showListeners: { [weak self] in
        await self?.popToRoot()
        self?.selectListenersTab()
      },
      showNowPlaying: { [weak self] in await self?.showNowPlaying() })
    // The album/artist button on Now Playing opens the loaded story's season (`render()` turns
    // it on while a story is loaded).
    CPNowPlayingTemplate.shared.add(self)
    observe()
    Task {
      // Launched by the car with no phone window: the usual launch work runs here instead
      // (it runs once, whoever asks first).
      await container.start()
      // Nobody selected: Listeners first, so a story is never started for nobody.
      if model.initialTab == .listeners { selectListenersTab() }
    }
  }

  func disconnect() {
    connected = false
    CPNowPlayingTemplate.shared.remove(self)
    CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = false
    container.carPlayActions = nil
    openLists = []
    setChoosingListeners(false)
  }

  // MARK: Listener choosing

  private func selectListenersTab() {
    tabBar.select(listenersList)
    setChoosingListeners(true)  // in case the delegate isn't told of a programmatic switch
  }

  private func setChoosingListeners(_ on: Bool) {
    guard on != choosingListeners else { return }
    choosingListeners = on
    if on {
      container.beginChoosingListeners(.carPlay)
    } else {
      container.endChoosingListeners(.carPlay)
    }
  }

  // MARK: Following the model

  /// Renders, then re-renders after any change to what it read.
  private func observe() {
    guard connected else { return }
    withObservationTracking {
      render()
    } onChange: { [weak self] in
      Task { @MainActor in self?.observe() }
    }
  }

  private func render() {
    // The album/artist button has somewhere to go only while a story is loaded.
    let hasSeason = model.levelsForCurrentStory != nil
    if CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled != hasSeason {
      CPNowPlayingTemplate.shared.isAlbumArtistButtonEnabled = hasSeason
    }
    renderContinue()
    renderCollections()
    renderListeners()
    // Playing indicators in the pushed lists follow the engine without a reload.
    for open in openLists { refreshPlaying(in: open.template) }
    let storyId = container.engine.current?.id
    if storyId != lastStoryId {
      lastStoryId = storyId
      Task { await container.refreshModels() }
    }
    // Listen counts or the selection changed: reload the pushed lists' rows.
    let version = container.modelsVersion
    let selection = container.selection.selectedIds
    if version != lastModelsVersion || selection != lastSelection {
      lastModelsVersion = version
      lastSelection = selection
      for open in openLists { Task { await reload(open.level) } }
    }
  }

  private func renderContinue() {
    let sections = model.continueSections
    let shape = Self.withoutPlaying(sections)
    if shape == shownContinue {
      refreshPlaying(in: continueList)
      return
    }
    shownContinue = shape
    continueList.updateSections(sections.map(storySection))
  }

  private func renderCollections() {
    // One item and one section are the Search row's.
    let sections = CarPlaySearch.leavingRoomForSearchRow(
      model.collectionSections, limits: model.limits)
    guard sections != shownCollections else { return }
    shownCollections = sections
    storiesList.updateSections(
      (sections.isEmpty ? [] : [search.section])
        + sections.map { drillDownSection($0, in: storiesList) })
  }

  private func renderListeners() {
    let rows = model.listenerRows
    let footer = model.listenersFooter
    if let shown = shownListeners, shown.0 == rows, shown.1 == footer { return }
    shownListeners = (rows, footer)
    let items = rows.map { row in
      let item = CPListItem(
        text: row.name, detailText: nil, image: avatar(row.symbol, hex: row.colorHex),
        accessoryImage: row.isSelected ? UIImage(systemName: "checkmark") : nil,
        accessoryType: .none)
      item.userInfo = row.id
      item.handler = { [weak self] _, completion in
        defer { completion() }
        self?.toggleListener(row.id)
      }
      return item
    }
    listenersList.updateSections(
      items.isEmpty ? [] : [CPListSection(items: items, header: footer, sectionIndexTitle: nil)])
  }

  private func refreshPlaying(in list: CPListTemplate) {
    for case let item as CPListItem in list.sections.flatMap(\.items) {
      guard let ref = item.userInfo as? CarPlayRowRef else { continue }
      let playing = model.isPlaying(ref)
      if item.isPlaying != playing { item.isPlaying = playing }
    }
  }

  private static func withoutPlaying(_ sections: [CarPlaySection]) -> [CarPlaySection] {
    sections.map { section in
      var copy = section
      for i in copy.items.indices { copy.items[i].isPlaying = false }
      return copy
    }
  }

  // MARK: Sections

  private func storySection(_ section: CarPlaySection) -> CPListSection {
    CPListSection(
      items: section.items.map(storyItem), header: section.header, sectionIndexTitle: nil)
  }

  private func storyItem(_ row: CarPlayItem) -> CPListItem {
    let item = listItem(row)
    item.isPlaying = row.isPlaying
    item.playingIndicatorLocation = .trailing
    item.handler = { [weak self] _, completion in
      defer { completion() }
      guard let self else { return }
      Task { await self.storyTapped(row.id) }
    }
    return item
  }

  /// Collection and season rows: tapping one pushes the next list down. `origin` is the list the
  /// rows are in: a tap only counts while that list is the one on screen.
  private func drillDownSection(_ section: CarPlaySection, in origin: CPListTemplate)
    -> CPListSection
  {
    CPListSection(
      items: section.items.map { row in
        let item = listItem(row)
        item.accessoryType = .disclosureIndicator
        if row.kind == .season {
          item.isPlaying = row.isPlaying
          // Leading: the trailing side is the disclosure arrow's.
          item.playingIndicatorLocation = .leading
        }
        item.handler = { [weak self, weak origin] _, completion in
          // The row shows a spinner until the list is pushed.
          Task {
            defer { completion() }
            guard let origin else { return }
            switch row.kind {
            case .collection: await self?.openCollection(row.id, from: origin)
            case .season: await self?.openSeason(row.id, from: origin)
            case .story: break
            }
          }
        }
        return item
      }, header: section.header, sectionIndexTitle: nil)
  }

  /// Rows of a pushed list: seasons drill down, stories play.
  private func section(
    _ section: CarPlaySection, at level: CarPlayLevel, in origin: CPListTemplate
  ) -> CPListSection {
    switch level {
    case .seasons: return drillDownSection(section, in: origin)
    case .stories: return storySection(section)
    }
  }

  /// Title, detail and artwork (from the cache now, else loaded and set when it arrives).
  private func listItem(_ row: CarPlayItem) -> CPListItem {
    let url = row.artworkURL
    let item = CPListItem(
      text: row.title, detailText: row.detail, image: url.flatMap { thumbnails[$0] })
    item.userInfo = row.ref
    if let url, thumbnails[url] == nil {
      Task { [weak self, weak item] in
        guard let image = await self?.thumbnail(url) else { return }
        item?.setImage(image)
      }
    }
    return item
  }

  /// The cover drawn for the car's screen (its scale), aspect-filled to the list image size.
  /// Concurrent requests for one URL share a load.
  private func thumbnail(_ url: URL) async -> UIImage? {
    if let hit = thumbnails[url] { return hit }
    if let running = loading[url] { return await running.value }
    let task = Task { [weak self] () -> UIImage? in
      guard let self, let image = await ArtworkCache.shared.image(for: url) else { return nil }
      return self.render { rect in
        let scale = max(
          rect.width / max(image.size.width, 1), rect.height / max(image.size.height, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        UIBezierPath(rect: rect).addClip()
        image.draw(
          in: CGRect(
            x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2,
            width: size.width, height: size.height))
      }
    }
    loading[url] = task
    let image = await task.value
    loading[url] = nil
    if let image { thumbnails[url] = image }
    return image
  }

  /// The profile's symbol on its colour, like the phone's avatar (cached).
  private func avatar(_ symbol: String, hex: String) -> UIImage {
    let key = symbol + hex
    if let hit = avatars[key] { return hit }
    let image = render { rect in
      UIColor(Color(hexString: hex) ?? .gray).setFill()
      UIBezierPath(ovalIn: rect).fill()
      let text = symbol as NSString
      let font = UIFont.systemFont(ofSize: rect.height * 0.55)
      let textSize = text.size(withAttributes: [.font: font])
      text.draw(
        at: CGPoint(x: (rect.width - textSize.width) / 2, y: (rect.height - textSize.height) / 2),
        withAttributes: [.font: font])
    }
    avatars[key] = image
    return image
  }

  /// Draws at `CPListItem.maximumImageSize` for the car's display (scale and range).
  private func render(_ draw: (CGRect) -> Void) -> UIImage {
    let size = CPListItem.maximumImageSize
    let format = UIGraphicsImageRendererFormat(for: interface.carTraitCollection)
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      draw(CGRect(origin: .zero, size: size))
    }
  }

  // MARK: Actions

  private func storyTapped(_ id: String) async {
    switch model.action(forStory: id) {
    case .showListeners:
      _ = beginNavigation()
      await popToRoot()
      selectListenersTab()
    case .play:
      setChoosingListeners(false)  // a pending pick applies before the story starts
      await container.play(id)
      if container.engine.current?.id == id { await showNowPlaying() }
    case .resume:
      await container.audio.resume()
      await showNowPlaying()
    case .showNowPlaying:
      await showNowPlaying()
    }
  }

  /// While the Listeners tab is up the change waits for the tab to be left (the container
  /// ignores changes mid-choice); otherwise it is applied the usual, debounced way.
  private func toggleListener(_ id: String) {
    container.who.toggle(id)
    guard !container.isChoosingListeners else { return }
    container.selectionDidChange()
  }

  /// Starts a navigation: any open still on its way is dropped.
  private func beginNavigation() -> Int {
    navigation += 1
    return navigation
  }

  /// Whether `origin` is the list showing now: the Stories tab with nothing pushed, or the
  /// topmost pushed list (a tap from a list that has since been covered or replaced doesn't
  /// count).
  private func isShowing(_ origin: CPListTemplate) -> Bool {
    // A pop that was never reported must not leave lists tracked that are no longer there, or
    // the Stories tab could never open a collection again.
    let stack = interface.templates
    openLists.removeAll { open in !stack.contains(where: { $0 === open.template }) }
    guard let top = openLists.last else { return origin === storiesList }
    return top.template === origin
  }

  /// Opens a collection from the Stories tab: its seasons, or its stories when it has one season.
  /// Replaces any other pushed list (pops to the root first).
  private func openCollection(_ id: String, from origin: CPListTemplate) async {
    guard isShowing(origin), let level = model.firstLevel(forCollection: id) else { return }
    await open([level])
  }

  /// Now Playing's album/artist button: the loaded story's season, like the drill-down gets
  /// there (the collection's seasons, then its stories with the story marked as playing; just the
  /// stories for a collection with one season). Replaces whatever is pushed, Now Playing
  /// included (Back goes to the seasons, then the tabs).
  private func openCurrentSeason() async {
    guard connected, let levels = model.levelsForCurrentStory else { return }
    await open(levels)
  }

  /// Pops to the root, then pushes a list for each of `levels` (a collection's first level, or
  /// its seasons and then one season's stories). Gives up when another navigation started
  /// while it read the rows, popped or pushed.
  private func open(_ levels: [CarPlayLevel]) async {
    let token = beginNavigation()
    var lists: [[CarPlaySection]] = []
    for level in levels { lists.append(await model.sections(for: level)) }
    guard connected, token == navigation else { return }
    await popToRoot()
    guard connected, token == navigation else { return }
    for (i, level) in levels.enumerated() {
      // Only the last list is animated in: the lists under it are just there to go Back to.
      let animated = i == levels.count - 1
      if i > 0, let above = openLists.last?.template {
        // The stack can't take another list (or CarPlay refuses it): the stories take the place
        // of the seasons in the list on screen, as when a season is opened there.
        guard CarPlayModel.canPush(onStackOfDepth: interface.templates.count) else {
          showInPlace(level, lists[i], of: above)
          return
        }
        guard await push(level, lists[i], animated: animated) else {
          showInPlace(level, lists[i], of: above)
          return
        }
      } else if !(await push(level, lists[i], animated: animated)) {
        return
      }
      guard connected, token == navigation else { return }
    }
  }

  /// Opens a season's stories above its seasons list. Does nothing unless that list is the one
  /// on screen (a tap from a list that has since been covered or replaced).
  private func openSeason(_ seasonId: String, from origin: CPListTemplate) async {
    guard isShowing(origin), let top = openLists.last, case .seasons = top.level else { return }
    let level = CarPlayLevel.stories(seasonId: seasonId)
    let token = beginNavigation()
    let sections = await model.sections(for: level)
    guard connected, token == navigation, openLists.last?.template === origin,
      interface.topTemplate === origin
    else { return }
    guard CarPlayModel.canPush(onStackOfDepth: interface.templates.count) else {
      showInPlace(level, sections, of: origin)
      return
    }
    if !(await push(level, sections)) { showInPlace(level, sections, of: origin) }
  }

  /// Pushes a list for `level`; false when CarPlay refused it (nothing is tracked then).
  @discardableResult
  private func push(
    _ level: CarPlayLevel, _ sections: [CarPlaySection], animated: Bool = true
  ) async -> Bool {
    let list = CPListTemplate(title: model.title(for: level), sections: [])
    list.updateSections(sections.map { section($0, at: level, in: list) })
    list.emptyViewTitleVariants = [CarPlayModel.storiesEmpty.title]
    openLists.append((level, list))
    do {
      _ = try await interface.pushTemplate(list, animated: animated)
      return true
    } catch {
      openLists.removeAll { $0.template === list }
      return false
    }
  }

  /// The stack can't take another list: the stories take the place of the seasons in the one on
  /// screen (Back leaves the collection instead of going to the seasons).
  private func showInPlace(
    _ level: CarPlayLevel, _ sections: [CarPlaySection], of template: CPListTemplate
  ) {
    guard let i = openLists.firstIndex(where: { $0.template === template }) else { return }
    openLists[i].level = level
    template.updateSections(sections.map { section($0, at: level, in: template) })
  }

  private func reload(_ level: CarPlayLevel) async {
    let sections = await model.sections(for: level)
    // Still open, and still showing this level, after the read.
    guard let open = openLists.first(where: { $0.level == level }) else { return }
    open.template.updateSections(sections.map { section($0, at: level, in: open.template) })
  }

  /// Now Playing (fed by `NowPlayingController` through `MPNowPlayingInfoCenter`), pushed from
  /// the root.
  private func showNowPlaying() async {
    guard connected, !(interface.topTemplate is CPNowPlayingTemplate) else { return }
    _ = beginNavigation()
    await popToRoot()
    _ = try? await interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
  }

  private func popToRoot() async {
    openLists = []
    guard interface.templates.count > 1 else { return }
    _ = try? await interface.popToRootTemplate(animated: false)
  }
}

extension CarPlayTemplates: CPNowPlayingTemplateObserver {
  /// The system calls observers on the main thread, but the protocol isn't main-actor isolated.
  nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(
    _ nowPlayingTemplate: CPNowPlayingTemplate
  ) {
    Task { @MainActor in await self.openCurrentSeason() }
  }
}

extension CarPlayTemplates: CPTabBarTemplateDelegate {
  /// Entering Listeners begins choosing; leaving it applies the pick.
  func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
    setChoosingListeners(selectedTemplate === listenersList)
  }
}

extension CarPlayTemplates: CPInterfaceControllerDelegate {
  /// Something covered the tabs (the system's Now Playing button, a pushed list): Listeners is
  /// left, so the pick applies. The tabs came back on Listeners: choosing again.
  func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
    guard connected else { return }
    // The tab bar's own lists appear with it (and on tab switches): same as the tab bar.
    if aTemplate === tabBar || tabBar.templates.contains(where: { $0 === aTemplate }) {
      setChoosingListeners(tabBar.selectedTemplate === listenersList)
    } else {
      setChoosingListeners(false)
    }
  }

  /// A pushed list was popped (Back): forget it, and any above it. One covered by another list
  /// or by Now Playing is still on the stack, and kept.
  func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
    guard let i = openLists.firstIndex(where: { $0.template === aTemplate }),
      !interface.templates.contains(where: { $0 === aTemplate })
    else { return }
    openLists.removeSubrange(i...)  // lists above it went with it
  }
}

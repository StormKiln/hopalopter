import CarPlay
import MWPKit
import Observation
import SwiftUI
import UIKit

/// The CarPlay screens: a tab bar with Continue, Stories and Listeners, built from
/// `CarPlayModel` (which makes the decisions; this file only maps it to templates).
///
/// Depth is at most root + 1: Stories pushes one collection list, and Now Playing is pushed
/// from the root (anything already pushed is popped first). Lists follow the model through
/// observation and are updated in place, never re-pushed; a change that only moves the playing
/// indicator touches just that flag.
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
  /// The pushed collection, if any (Stories → a collection).
  private var openCollection: (id: String, template: CPListTemplate)?
  private var connected = false
  /// The Listeners tab holds the car's listener-choosing token.
  private var choosingListeners = false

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
    openCollection = nil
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
    renderContinue()
    renderCollections()
    renderListeners()
    // Playing indicators in the pushed collection follow the engine without a reload.
    if let open = openCollection { refreshPlaying(in: open.template) }
    let storyId = container.engine.current?.id
    if storyId != lastStoryId {
      lastStoryId = storyId
      Task { await container.refreshModels() }
    }
    // Listen counts or the selection changed: reload the pushed collection's rows.
    let version = container.modelsVersion
    let selection = container.selection.selectedIds
    if version != lastModelsVersion || selection != lastSelection {
      lastModelsVersion = version
      lastSelection = selection
      if let open = openCollection { Task { await reloadCollection(open.id) } }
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
    let sections = model.collectionSections
    guard sections != shownCollections else { return }
    shownCollections = sections
    storiesList.updateSections(sections.map(collectionSection))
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
      guard let id = item.userInfo as? String else { continue }
      let playing = model.isPlaying(id)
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

  private func collectionSection(_ section: CarPlaySection) -> CPListSection {
    CPListSection(
      items: section.items.map { row in
        let item = listItem(row)
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
          // The row shows a spinner until the list is pushed.
          Task {
            defer { completion() }
            await self?.openCollection(row.id)
          }
        }
        return item
      }, header: section.header, sectionIndexTitle: nil)
  }

  /// Title, detail and artwork (from the cache now, else loaded and set when it arrives).
  private func listItem(_ row: CarPlayItem) -> CPListItem {
    let url = row.artworkURL
    let item = CPListItem(
      text: row.title, detailText: row.detail, image: url.flatMap { thumbnails[$0] })
    item.userInfo = row.id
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

  /// Pushes the collection's seasons (replacing any other pushed list: depth stays root + 1).
  private func openCollection(_ id: String) async {
    let sections = await model.storySections(collectionId: id)
    guard connected else { return }
    await popToRoot()
    let list = CPListTemplate(
      title: model.collectionTitle(id), sections: sections.map(storySection))
    list.emptyViewTitleVariants = [CarPlayModel.storiesEmpty.title]
    openCollection = (id, list)
    _ = try? await interface.pushTemplate(list, animated: true)
  }

  private func reloadCollection(_ id: String) async {
    let sections = await model.storySections(collectionId: id)
    guard let open = openCollection, open.id == id else { return }
    open.template.updateSections(sections.map(storySection))
  }

  /// Now Playing (fed by `NowPlayingController` through `MPNowPlayingInfoCenter`), pushed from
  /// the root.
  private func showNowPlaying() async {
    guard connected, !(interface.topTemplate is CPNowPlayingTemplate) else { return }
    await popToRoot()
    _ = try? await interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
  }

  private func popToRoot() async {
    openCollection = nil
    guard interface.templates.count > 1 else { return }
    _ = try? await interface.popToRootTemplate(animated: false)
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

  /// The pushed collection was popped (Back): forget it. Covered by Now Playing it is still on
  /// the stack, and kept.
  func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
    guard let open = openCollection, open.template === aTemplate,
      !interface.templates.contains(where: { $0 === aTemplate })
    else { return }
    openCollection = nil
  }
}

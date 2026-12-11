import CarPlay
import MWPCore
import MWPKit
import UIKit

/// Search by keyboard, for when the car is parked: a "Search" row in Stories that pushes
/// `CPSearchTemplate` (allowed for audio apps from iOS 27, CarPlay Developer Guide, Templates).
/// Typing lists matching stories (`CarPlaySearch`, which is `StorySearch`); the keyboard's
/// search button pushes the same stories as a list. Picking one is the same as tapping it in
/// Stories (`onPick`), so nobody selected opens Listeners instead of playing.
///
/// Many cars switch the keyboard off while driving (`CPSessionConfiguration.limitedUserInterfaces`);
/// the row then says so and does nothing. Voice is Siri's (`SiriPlayMediaHandler`), never the
/// phone's microphone: audio apps may not record in CarPlay.
@MainActor final class CarPlaySearchController: NSObject {
  private let container: AppContainer
  private let interface: CPInterfaceController
  private let onPick: (String) async -> Void
  private var session: CPSessionConfiguration?
  private var memo: (version: Int?, search: CarPlaySearch)?
  private var lastText = ""
  private let row: CPListItem

  /// The row to show in the Stories list.
  var section: CPListSection { CPListSection(items: [row]) }

  init(
    container: AppContainer, interface: CPInterfaceController,
    onPick: @escaping (String) async -> Void
  ) {
    self.container = container
    self.interface = interface
    self.onPick = onPick
    row = CPListItem(
      text: "Search", detailText: Self.detail(keyboardLimited: false),
      image: UIImage(systemName: "magnifyingglass"), accessoryImage: nil,
      accessoryType: .disclosureIndicator)
    super.init()
    row.handler = { [weak self] _, completion in
      defer { completion() }
      guard let self, !self.isKeyboardLimited else { return }
      Task { await self.openSearch() }
    }
    let session = CPSessionConfiguration(delegate: self)
    self.session = session
    row.setDetailText(Self.detail(keyboardLimited: isKeyboardLimited))
  }

  private var isKeyboardLimited: Bool {
    session?.limitedUserInterfaces.contains(.keyboard) ?? false
  }

  private static func detail(keyboardLimited: Bool) -> String {
    keyboardLimited ? "Available when parked" : "Type a story name"
  }

  private func openSearch() async {
    let template = CPSearchTemplate()
    template.delegate = self
    lastText = ""
    _ = try? await interface.pushTemplate(template, animated: true)
  }

  private func items(for text: String) -> [CPListItem] {
    guard let index = container.catalog.index else { return [] }
    let version = container.catalog.catalogVersion
    if memo?.version != version || memo == nil {
      memo = (version, CarPlaySearch(index))
    }
    let rows =
      memo?.search.rows(for: text, limit: max(0, container.carPlay.limits.maxItems)) ?? []
    return rows.map { row in
      let item = CPListItem(text: row.title, detailText: row.detail)
      item.userInfo = row.id
      item.handler = { [weak self] _, completion in
        Task {
          await self?.onPick(row.id)
          completion()
        }
      }
      return item
    }
  }
}

extension CarPlaySearchController: CPSearchTemplateDelegate {
  func searchTemplate(
    _ searchTemplate: CPSearchTemplate, updatedSearchText searchText: String,
    completionHandler: @escaping ([CPListItem]) -> Void
  ) {
    lastText = searchText
    completionHandler(items(for: searchText))
  }

  func searchTemplate(
    _ searchTemplate: CPSearchTemplate, selectedResult item: CPListItem,
    completionHandler: @escaping () -> Void
  ) {
    guard let id = item.userInfo as? String else { return completionHandler() }
    Task {
      await onPick(id)
      completionHandler()
    }
  }

  /// The keyboard's search button: the stories found, as a list.
  func searchTemplateSearchButtonPressed(_ searchTemplate: CPSearchTemplate) {
    let found = items(for: lastText)
    let list = CPListTemplate(title: "Search", sections: [CPListSection(items: found)])
    list.emptyViewTitleVariants = ["No stories found"]
    Task { _ = try? await interface.pushTemplate(list, animated: true) }
  }
}

extension CarPlaySearchController: CPSessionConfigurationDelegate {
  func sessionConfiguration(
    _ sessionConfiguration: CPSessionConfiguration,
    limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface
  ) {
    row.setDetailText(Self.detail(keyboardLimited: limitedUserInterfaces.contains(.keyboard)))
  }
}

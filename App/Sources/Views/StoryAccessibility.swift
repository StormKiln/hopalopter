import MWPKit

extension AppContainer {
  /// "Ivy heard it once", "Theo heard it 3 times" for each listener with a listen: the
  /// VoiceOver wording of a story row's dots, in season lists and in search results.
  func heardPhrases(for dots: [ListenDots]) -> [String] {
    let byId = Dictionary(
      profiles.profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    return dots.compactMap { group in
      guard group.count > 0, let name = byId[group.profileId] else { return nil }
      return group.count == 1 ? "\(name) heard it once" : "\(name) heard it \(group.count) times"
    }
  }
}

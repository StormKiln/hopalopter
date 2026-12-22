import Foundation
import Testing

@testable import MWPCore

/// The library the cases run on, in library order: a1...a8 (collection A, season 1 is a1-a4 and
/// season 2 is a5-a8), then b1-b3 (collection B). Collection "hollow" sits between them with no
/// stories, and so does not stop the walk.
@Suite struct AutoDownloadPlannerTests {
  private static let library = makeLibrary()

  /// The library above, without the stories in `omitting` (stories that have left the catalog).
  private static func makeLibrary(omitting: Set<String> = []) -> CatalogIndex {
    func ep(_ id: String, season: String, number: Int, order: Int) -> Episode {
      Episode(
        id: id, seasonId: season, number: number, title: id, durationSec: 600,
        audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: order)
    }
    func season(_ id: String, _ collection: String, _ n: Int) -> Season {
      Season(id: id, collectionId: collection, number: n, title: id, order: n, sizeBytes: 1)
    }
    let collections = [
      StoryCollection(id: "A", title: "A", order: 1),
      StoryCollection(id: "hollow", title: "Hollow", order: 2),
      StoryCollection(id: "B", title: "B", order: 3),
    ]
    let seasons = [season("A1", "A", 1), season("A2", "A", 2), season("B1", "B", 1)]
    var episodes: [Episode] = []
    for n in 1...4 { episodes.append(ep("a\(n)", season: "A1", number: n, order: n)) }
    for n in 5...8 { episodes.append(ep("a\(n)", season: "A2", number: n - 4, order: n - 4)) }
    for n in 1...3 { episodes.append(ep("b\(n)", season: "B1", number: n, order: n)) }
    return CatalogIndex(
      Catalog(
        version: 1, collections: collections, seasons: seasons,
        episodes: episodes.filter { !omitting.contains($0.id) }))
  }

  private static func profile(_ id: String, sortOrder: Int = 0, deleted: Bool = false) -> Profile {
    Profile(
      id: id, name: id, avatar: Avatar(symbol: "star", colorHex: "#FFFFFF"), sortOrder: sortOrder,
      updatedAt: Date(timeIntervalSince1970: 0), deviceId: "d", deleted: deleted)
  }

  typealias Place = AutoDownloadPlanner.Place

  /// The story a listener is on, part way through it.
  private static func on(_ episodeId: String, at position: Double = 30) -> Place {
    Place(episodeId: episodeId, positionSec: position, startedAt: t(1), lastListen: nil)
  }

  /// The story a listener heard to the end (saved place back at 0:00, a listen recorded).
  private static func finished(_ episodeId: String) -> Place {
    Place(episodeId: episodeId, positionSec: 0, startedAt: t(1), lastListen: t(2))
  }

  private static func plan(
    _ places: [String: Place], profiles: [Profile]? = nil, window: Int = 3,
    index: CatalogIndex? = library
  ) -> [String] {
    let profiles = profiles ?? places.keys.sorted().map { profile($0) }
    return AutoDownloadPlanner.plan(
      index: index, profiles: profiles, places: places, window: window)
  }

  // MARK: One listener

  struct OneListener: Sendable, CustomTestStringConvertible {
    var name: String
    var place: Place?
    var window: Int
    var expected: [String]
    var testDescription: String { name }
  }

  static let oneListenerCases: [OneListener] = [
    .init(name: "mid-collection", place: on("a5"), window: 3, expected: ["a5", "a6", "a7"]),
    .init(name: "W=0 plans nothing", place: on("a5"), window: 0, expected: []),
    .init(name: "a negative window plans nothing", place: on("a5"), window: -2, expected: []),
    .init(name: "W=1 is the current story only", place: on("a5"), window: 1, expected: ["a5"]),
    .init(
      name: "the window runs on into the next collection", place: on("a8"), window: 3,
      expected: ["a8", "b1", "b2"]),
    .init(
      name: "it crosses seasons", place: on("a4"), window: 3, expected: ["a4", "a5", "a6"]),
    .init(
      name: "it stops at the library's last story", place: on("b2"), window: 5,
      expected: ["b2", "b3"]),
    .init(
      name: "a huge window is the rest of the library", place: on("a7"), window: .max,
      expected: ["a7", "a8", "b1", "b2", "b3"]),
    .init(
      name: "no place starts at the first story of the first collection", place: nil, window: 3,
      expected: ["a1", "a2", "a3"]),
    .init(name: "no place, W=0", place: nil, window: 0, expected: []),
    .init(
      name: "heard to the end: the window starts at the next story", place: finished("a5"),
      window: 3, expected: ["a6", "a7", "a8"]),
    .init(
      name: "heard to the end of a collection: on into the next", place: finished("a8"),
      window: 3, expected: ["b1", "b2", "b3"]),
    .init(
      name: "heard the library's last story: nothing left", place: finished("b3"), window: 3,
      expected: []),
    .init(
      name: "heard before but listening again part way: the current story",
      place: Place(
        episodeId: "a5", positionSec: 120, startedAt: t(1), lastListen: t(2)), window: 2,
      expected: ["a5", "a6"]),
    .init(
      name: "at 0:00 with no listen: the current story", place: on("a5", at: 0), window: 2,
      expected: ["a5", "a6"]),
    .init(
      name: "a story that left the catalog gives no place to anchor", place: on("gone"),
      window: 3, expected: []),
    .init(
      name: "a finished story that left the catalog", place: finished("gone"), window: 3,
      expected: []),
  ]

  @Test(arguments: oneListenerCases)
  func oneListener(_ c: OneListener) {
    let places = c.place.map { ["p": $0] } ?? [:]
    #expect(Self.plan(places, profiles: [Self.profile("p")], window: c.window) == c.expected)
  }

  @Test func defaultWindowIs3() {
    #expect(AutoDownloadPlanner.defaultWindow == 3)
    let plan = AutoDownloadPlanner.plan(
      index: Self.library, profiles: [Self.profile("p")], places: ["p": Self.on("a5")])
    #expect(plan == ["a5", "a6", "a7"])
  }

  // MARK: Several listeners

  struct Listeners: Sendable, CustomTestStringConvertible {
    var name: String
    var profiles: [Profile]
    var places: [String: Place]
    var window: Int = 3
    var expected: [String]
    var testDescription: String { name }
  }

  static let severalCases: [Listeners] = [
    .init(
      name: "overlapping windows list the overlap once, at its first use",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("a5"), "y": on("a6")], expected: ["a5", "a6", "a7", "a8"]),
    .init(
      name: "every profile's next story comes before anyone's second, in profile order",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("a5"), "y": on("a3")], expected: ["a5", "a3", "a6", "a4", "a7"]),
    .init(
      name: "three profiles interleave by depth",
      profiles: [
        profile("x", sortOrder: 1), profile("y", sortOrder: 2), profile("z", sortOrder: 3),
      ],
      places: ["x": on("a1"), "y": on("b1"), "z": on("a5")],
      expected: ["a1", "b1", "a5", "a2", "b2", "a6", "a3", "b3", "a7"]),
    .init(
      name: "the same place twice is planned once",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("a5"), "y": on("a5", at: 200)], expected: ["a5", "a6", "a7"]),
    .init(
      name: "one profile's finished story is another's current one",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": finished("a4"), "y": on("a6")], expected: ["a5", "a6", "a7", "a8"]),
    .init(
      name: "profiles follow sortOrder, not the order they were passed in",
      profiles: [profile("late", sortOrder: 2), profile("early", sortOrder: 1)],
      places: ["late": on("b1"), "early": on("a1")],
      expected: ["a1", "b1", "a2", "b2", "a3", "b3"]),
    .init(
      name: "equal sortOrder breaks on the profile id",
      profiles: [profile("m"), profile("k"), profile("z")],
      places: ["m": on("a3"), "k": on("a1"), "z": on("b1")], window: 1,
      expected: ["a1", "a3", "b1"]),
    .init(
      name: "a deleted profile contributes nothing",
      profiles: [profile("x", sortOrder: 1, deleted: true), profile("y", sortOrder: 2)],
      places: ["x": on("a5"), "y": on("b1")], expected: ["b1", "b2", "b3"]),
    .init(
      name: "a deleted profile with no place does not start at the first story",
      profiles: [profile("x", deleted: true)], places: [:], expected: []),
    .init(
      name: "a place for a profile that is not in the list contributes nothing",
      profiles: [profile("y")], places: ["ghost": on("a5"), "y": on("b1")],
      expected: ["b1", "b2", "b3"]),
    .init(
      name: "a profile with no place starts at the first story, the others from theirs",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["y": on("a5")], expected: ["a1", "a5", "a2", "a6", "a3", "a7"]),
    .init(
      name: "two profiles with no place share the first stories",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)], places: [:],
      expected: ["a1", "a2", "a3"]),
    .init(
      name: "a profile whose story left the catalog does not hide the others",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("gone"), "y": on("a7")], expected: ["a7", "a8", "b1"]),
    .init(
      name: "a finished profile at the end of the library does not hide the others",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": finished("b3"), "y": on("a7")], expected: ["a7", "a8", "b1"]),
    .init(
      name: "W=0 plans nothing for any number of profiles",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("a5"), "y": on("a1")], window: 0, expected: []),
    .init(
      name: "the window is per profile, so a wide one still lists each story once",
      profiles: [profile("x", sortOrder: 1), profile("y", sortOrder: 2)],
      places: ["x": on("a7"), "y": on("a8")], window: 4,
      expected: ["a7", "a8", "b1", "b2", "b3"]),
    .init(
      name: "no profiles, no plan", profiles: [], places: ["x": on("a5")], expected: []),
  ]

  @Test(arguments: severalCases)
  func severalListeners(_ c: Listeners) {
    #expect(Self.plan(c.places, profiles: c.profiles, window: c.window) == c.expected)
  }

  // MARK: Catalog edges

  @Test func noCatalogPlansNothing() {
    #expect(Self.plan(["p": Self.on("a5")], profiles: [Self.profile("p")], index: nil).isEmpty)
    #expect(Self.plan([:], profiles: [Self.profile("p")], index: nil).isEmpty)
  }

  @Test func anEmptyCatalogPlansNothing() {
    let empty = CatalogIndex(Catalog(version: 1, collections: [], seasons: [], episodes: []))
    #expect(Self.plan([:], profiles: [Self.profile("p")], index: empty).isEmpty)
    #expect(Self.plan(["p": Self.on("a5")], profiles: [Self.profile("p")], index: empty).isEmpty)
  }

  @Test func aStoryWithNoPlaceInTheLibraryIsNotAnAnchorOrPlanned() {
    // "orphan" is in the catalog but its season is not, so it has no place in the library order.
    let catalog = Catalog(
      version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
      seasons: [Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)],
      episodes: ["e1", "e2"].enumerated().map { i, id in
        Episode(
          id: id, seasonId: "s", number: i + 1, title: id, durationSec: 60, audioPath: "p",
          format: .m4a, sizeBytes: 1, sha256: "x", order: i + 1)
      } + [
        Episode(
          id: "orphan", seasonId: "missing", number: 1, title: "o", durationSec: 60,
          audioPath: "p", format: .m4a, sizeBytes: 1, sha256: "x", order: 1)
      ])
    let index = CatalogIndex(catalog)
    #expect(Self.plan(["p": Self.on("orphan")], profiles: [Self.profile("p")], index: index) == [])
    #expect(Self.plan([:], profiles: [Self.profile("p")], index: index) == ["e1", "e2"])
  }

  @Test func aStoryThatLeftTheCatalogMidWindowIsSkippedAndTheWindowStaysFull() {
    let index = Self.makeLibrary(omitting: ["a6"])
    #expect(
      Self.plan(["p": Self.on("a5")], profiles: [Self.profile("p")], index: index)
        == ["a5", "a7", "a8"])
    // A finished profile whose next story is the one that left starts at the one after it.
    #expect(
      Self.plan(["p": Self.finished("a5")], profiles: [Self.profile("p")], index: index)
        == ["a7", "a8", "b1"])
  }

  // MARK: Properties

  @Test func theSameInputsGiveTheSamePlan() {
    let profiles = [Self.profile("x", sortOrder: 1), Self.profile("y", sortOrder: 2)]
    let places = ["x": Self.on("a6"), "y": Self.finished("a7")]
    let first = Self.plan(places, profiles: profiles)
    for _ in 0..<20 { #expect(Self.plan(places, profiles: profiles) == first) }
    #expect(first == ["a6", "a8", "a7", "b1", "b2"])
  }

  /// A small seeded generator (SplitMix64), so a failing sweep is the same on every run.
  private struct Seeded {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return Int((z ^ (z >> 31)) % UInt64(bound))
    }
  }

  @Test func everyProfileGetsItsOwnWindowAndEachStoryIsListedOnce() {
    let all = ["a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "b1", "b2", "b3"]
    var rng = Seeded(state: 71)
    for _ in 0..<500 {
      let window = rng.next(13)
      let profiles = (0..<(1 + rng.next(5))).map { Self.profile("p\($0)", sortOrder: $0) }
      var places: [String: Place] = [:]
      var slices: [[String]] = []
      for profile in profiles {
        let start = rng.next(all.count)
        let isFinished = rng.next(2) == 0
        places[profile.id] =
          isFinished ? Self.finished(all[start]) : Self.on(all[start])
        let from = start + (isFinished ? 1 : 0)
        slices.append(Array(all[from...].prefix(window)))
      }
      let plan = Self.plan(places, profiles: profiles, window: window)
      #expect(Set(plan).count == plan.count)
      #expect(plan.allSatisfy { Self.library.episode($0) != nil })
      // The union of the profiles' own windows, by depth then profile order, each story once.
      var expected: [String] = []
      for depth in 0..<max(window, 1) {
        for slice in slices where depth < slice.count && !expected.contains(slice[depth]) {
          expected.append(slice[depth])
        }
      }
      #expect(plan == expected)
      #expect(Set(plan) == Set(slices.joined()))
      for slice in slices { if let first = slice.first { #expect(plan.contains(first)) } }
    }
  }
}

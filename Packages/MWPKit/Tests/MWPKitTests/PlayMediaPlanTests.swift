import Foundation
import MWPCore
import Testing

@testable import MWPKit

@Suite struct PlayMediaPlanTests {
  private static func episode(_ id: String, _ n: Int, _ title: String, _ description: String? = nil)
    -> Episode
  {
    Episode(
      id: id, seasonId: "s", number: n, title: title, description: description, durationSec: 60,
      audioPath: "\(id).m4a", format: .m4a, sizeBytes: 1, sha256: "x", order: n)
  }

  private static let index = CatalogIndex(
    Catalog(
      version: 1, collections: [StoryCollection(id: "c", title: "Magic Woods", order: 1)],
      seasons: [Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)],
      episodes: [
        episode("e1", 1, "Whisker on the Lam", "A cat on the run."),
        episode("e2", 2, "Tomorrow, Or Today", "Jerome the vampire bat brings enemies back."),
        episode("e3", 3, "The Quiet Pond", "A day at the pond with Doggie."),
        episode("e4", 4, "Roo-Roo"),
      ]))

  private let resolver = SpokenStoryResolver(Self.index)

  // MARK: Names

  @Test func aTitleSaidAsItIsWrittenIsFound() {
    let answer = resolver.resolve("Whisker on the Lam")
    #expect(answer.episode?.id == "e1")
    #expect(answer.reason == .title)
  }

  @Test func theWordsAroundANameAreLeftOff() {
    #expect(resolver.resolve("play the quiet pond please").episode?.id == "e3")
    #expect(resolver.resolve("the quiet pond story").episode?.id == "e3")
  }

  @Test func aMisheardTitleIsAClosePhrase() {
    // Recognition spells the pun "lamb".
    let answer = resolver.resolve("whisker on the lamb")
    #expect(answer.episode?.id == "e1")
    #expect(answer.reason == .closeTitle)
  }

  @Test func twoWordsRunTogetherAreRecoveredToADescriptionName() {
    let answer = resolver.resolve("to rome")
    #expect(answer.episode?.id == "e2")
  }

  @Test func aNameOnlyADescriptionHasFindsItsStory() {
    let answer = resolver.resolve("jerome")
    #expect(answer.episode?.id == "e2")
    #expect(answer.reason == .description)
  }

  @Test func aNearMissOfATitleWordIsSpelling() {
    let answer = resolver.resolve("rooroo")
    #expect(answer.episode?.id == "e4")
    let ponds = resolver.resolve("ponds")
    #expect(ponds.episode?.id == "e3")
    #expect(ponds.reason == .spelling)
  }

  @Test func nothingFoundHasNoEpisodeAndSaysSo() {
    let answer = resolver.resolve("xylophone orchestra")
    #expect(answer.episode == nil)
    #expect(answer.reason == .nothingFound)
  }

  @Test func aQueryOfOnlyFillerOrPunctuationIsEmpty() {
    #expect(resolver.resolve("   ").reason == .emptyQuery)
    #expect(resolver.resolve("?!").reason == .emptyQuery)
  }

  @Test func theSecondReadingRescuesAFirstOneWithNothingToSay() {
    let answer = resolver.resolve("hello world", alternatives: ["the quiet pond"])
    #expect(answer.episode?.id == "e3")
  }

  // MARK: Requests

  @Test func aNameBecomesAStory() {
    let plan = resolver.plan(for: PlayRequest(mediaName: "the quiet pond"))
    #expect(plan == .story(episodeId: "e3", title: "The Quiet Pond", reason: .title))
  }

  @Test func theLibraryIdentifierWinsOverTheName() {
    let plan = resolver.plan(for: PlayRequest(mediaName: "roo", mediaIdentifier: "e3"))
    #expect(plan == .story(episodeId: "e3", title: "The Quiet Pond", reason: .title))
  }

  @Test func anIdentifierThatIsNotInTheLibraryFallsBackToTheName() {
    let plan = resolver.plan(for: PlayRequest(mediaName: "the quiet pond", mediaIdentifier: "zz"))
    #expect(plan == .story(episodeId: "e3", title: "The Quiet Pond", reason: .title))
  }

  @Test func noNameResumes() {
    #expect(resolver.plan(for: PlayRequest()) == .continueListening)
    #expect(resolver.plan(for: PlayRequest(mediaName: "")) == .continueListening)
    #expect(resolver.plan(for: PlayRequest(mediaName: "   ")) == .continueListening)
  }

  @Test func thisOrMyStoriesResume() {
    #expect(resolver.plan(for: PlayRequest(refersToCurrent: true)) == .continueListening)
    #expect(
      resolver.plan(for: PlayRequest(mediaName: "something", refersToCurrent: true))
        == .continueListening)
  }

  @Test func theAppNamesAloneResume() {
    // "Play Magic Woods" sometimes arrives with the app's own name as the media name.
    #expect(resolver.plan(for: PlayRequest(mediaName: "Magic Woods")) == .continueListening)
    #expect(resolver.plan(for: PlayRequest(mediaName: "play magic woods")) == .continueListening)
  }

  @Test func nextAndPreviousAreCommands() {
    for said in ["next", "the next one", "play the next story", "Next Story!"] {
      #expect(resolver.plan(for: PlayRequest(mediaName: said)) == .next, "\(said)")
    }
    for said in ["previous", "the previous one", "previous story"] {
      #expect(resolver.plan(for: PlayRequest(mediaName: said)) == .previous, "\(said)")
    }
  }

  @Test func aTitleWithNextInItIsNotACommand() {
    let library = CatalogIndex(
      Catalog(
        version: 1, collections: [StoryCollection(id: "c", title: "C", order: 1)],
        seasons: [
          Season(id: "s", collectionId: "c", number: 1, title: "S", order: 1, sizeBytes: 1)
        ],
        episodes: [Self.episode("n1", 1, "Next Door Owl")]))
    let plan = SpokenStoryResolver(library).plan(
      for: PlayRequest(mediaName: "next door owl"))
    #expect(plan == .story(episodeId: "n1", title: "Next Door Owl", reason: .title))
  }

  @Test func anUnknownNameIsNotFoundAndKeepsWhatWasHeard() {
    let plan = resolver.plan(for: PlayRequest(mediaName: "xylophone orchestra"))
    #expect(plan == .notFound(heard: "xylophone orchestra"))
  }

  // MARK: Identifiers (what Siri carries from resolve to handle)

  @Test func everyPlanSurvivesItsIdentifier() {
    let plans: [PlayMediaPlan] = [
      .story(episodeId: "e3", title: "The Quiet Pond", reason: .title),
      .continueListening, .next, .previous,
    ]
    for plan in plans {
      let id = plan.identifier
      let back = PlayMediaPlan(identifier: id, index: Self.index)
      #expect(back?.identifier == id)
    }
    #expect(PlayMediaPlan(identifier: "nope", index: Self.index) == nil)
    #expect(PlayMediaPlan.notFound(heard: "x").identifier.isEmpty)
  }

  // MARK: Actions

  private func action(
    _ plan: PlayMediaPlan, nobody: Bool = false, loaded: String? = nil, playing: Bool = false
  ) -> PlayMediaAction {
    PlayMediaAction.decide(
      plan, selectionEmpty: nobody, loadedEpisodeId: loaded, isPlaying: playing)
  }

  private let pond = PlayMediaPlan.story(episodeId: "e3", title: "The Quiet Pond", reason: .title)

  @Test func nobodySelectedNeverPlaysAnything() {
    for plan in [pond, .continueListening, .next, .previous, .notFound(heard: "x")] {
      #expect(action(plan, nobody: true) == .askWhoIsListening)
      #expect(action(plan, nobody: true, loaded: "e3", playing: true) == .askWhoIsListening)
    }
  }

  @Test func aStoryStartsUnlessItIsAlreadyLoaded() {
    #expect(action(pond) == .start(episodeId: "e3"))
    #expect(action(pond, loaded: "e1", playing: true) == .start(episodeId: "e3"))
    #expect(action(pond, loaded: "e3", playing: false) == .resumeLoaded)
    #expect(action(pond, loaded: "e3", playing: true) == .alreadyPlaying)
  }

  @Test func continuingResumesTheLoadedStoryElseTheContinueStory() {
    #expect(action(.continueListening) == .startContinueStory)
    #expect(action(.continueListening, loaded: "e1", playing: false) == .resumeLoaded)
    #expect(action(.continueListening, loaded: "e1", playing: true) == .alreadyPlaying)
  }

  @Test func nextAndPreviousNeedAStoryToMoveFrom() {
    #expect(action(.next, loaded: "e1", playing: true) == .next)
    #expect(action(.previous, loaded: "e1", playing: false) == .previous)
    #expect(action(.next) == .startContinueStory)
    #expect(action(.previous) == .startContinueStory)
  }

  @Test func notFoundIsUnavailable() {
    #expect(action(.notFound(heard: "x")) == .storyNotFound)
  }
}

import XCTest

/// Drives the app with `-UITestFixture`: a fresh in-memory store, Ivy and Theo, nobody
/// selected, three silent 30 s stories (`make app-uitestfixture`) and animations off.
@MainActor
final class SmokeTests: XCTestCase {
  override func setUp() {
    continueAfterFailure = false
  }

  private func launch(_ extra: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-UITestFixture"] + extra
    app.launch()
    return app
  }

  /// Picks Ivy and Theo on "Who's listening?" and taps Listen.
  private func chooseListeners(_ app: XCUIApplication) {
    let ivy = app.buttons["who.tile.Ivy"]
    XCTAssertTrue(ivy.waitForExistence(timeout: 15), "Who's listening? did not appear")
    ivy.tap()
    app.buttons["who.tile.Theo"].tap()
    let listen = app.buttons["who.listen"]
    XCTAssertTrue(listen.isEnabled)
    listen.tap()
  }

  /// Elements the audit reports for contrast but that are verified fine elsewhere, by screen.
  /// Each is a single accessibility element spanning text plus avatars, cover art or the
  /// invisible AirPlay picker: the audit averages the whole frame, so the pictures fail it.
  /// The text colours themselves are pinned at 4.5:1 or better by MWPKit's ContrastTests
  /// (ink and inkSoft on every surface, and `TintPlan` on any cover tint).
  private static let contrastFalsePositives: [String: Set<String>] = [
    "Who's listening": ["Ivy", "Theo"],
    "Home": ["1", "Test Tales", "1 season"],
    "Collection": ["1 season"],
    "Now Playing": ["Test Tales, season 1, story 1", "Ivy and Theo", "AirPlay"],
  ]

  /// Runs the accessibility audit; any issue fails unless it is a known false positive:
  /// - Avatars are single emoji glyphs in a fixed-size circle, hidden from VoiceOver and named
  ///   by the profile beside them: contrast, clipping and Dynamic Type don't apply to them.
  /// - Disabled controls (Listen with nobody picked) are exempt from contrast (WCAG).
  /// - The labels in `contrastFalsePositives`, contrast only.
  /// - The search field, text clipping only (see the check below).
  /// - The Listen button's Dynamic Type: its text deliberately stops growing at accessibility1
  ///   so the tiles above stay visible (see WhoListeningView); the Dynamic Type test below
  ///   checks it is still whole and hittable at the largest size.
  /// - The text inside Now Playing's Cast and AirPlay tiles, Dynamic Type only: it uses the
  ///   same scaled font as Sleep and Speed, but the Cast SDK's button and the system route
  ///   picker are laid over them, so the audit calls them fixed-size.
  private func audit(_ app: XCUIApplication, _ screen: String) throws {
    try XCTContext.runActivity(named: "Accessibility audit: \(screen)") { _ in
      try app.performAccessibilityAudit { issue in
        let element = issue.element
        let label = element?.label ?? ""
        let type = issue.auditType
        let isEmoji =
          !label.isEmpty && label.unicodeScalars.allSatisfy { $0.properties.isEmojiPresentation }
        if isEmoji, type == .contrast || type == .textClipped || type == .dynamicType {
          return true
        }
        if type == .contrast, element?.isEnabled == false { return true }
        if type == .contrast, Self.contrastFalsePositives[screen]?.contains(label) == true {
          return true
        }
        if type == .dynamicType, element?.identifier == "who.listen" { return true }
        // The search field once it holds text: the audit calls the whole 362 x 52 pt field
        // clipped although its text is whole in the screenshots (docs/design/screenshots).
        if type == .textClipped, element?.identifier == "search.field" { return true }
        if type == .dynamicType, screen == "Now Playing", let frame = element?.frame,
          ["nowplaying.cast", "nowplaying.airplay"].contains(where: {
            self.element(app, $0).frame.contains(frame)
          })
        {
          return true
        }
        // Name the screen and element in the test log; the audit then reports the failure.
        XCTContext.runActivity(
          named: "[\(screen)] \(issue.compactDescription): '\(label)'") { _ in }
        return false
      }
    }
  }

  /// Waits until `element` is gone (e.g. the previous screen has finished fading out).
  private func waitForDisappearance(_ element: XCUIElement, timeout: TimeInterval = 10) {
    let gone = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: element)
    XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: timeout), .completed)
  }

  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Taps Home's first Continue / first story card until the mini player shows a title.
  private func startFirstStory(_ app: XCUIApplication) {
    let play = app.buttons["home.continue.play"]
    XCTAssertTrue(play.waitForExistence(timeout: 10))
    play.tap()
    XCTAssertTrue(element(app, "mini.title").waitForExistence(timeout: 10))
  }

  func testSelectListenPlayNext() {
    let app = launch()
    chooseListeners(app)
    startFirstStory(app)
    let mini = element(app, "mini.title")
    XCTAssertTrue(mini.label.contains("The Lantern Path"), "mini player: \(mini.label)")

    mini.tap()
    let title = element(app, "nowplaying.title")
    XCTAssertTrue(title.waitForExistence(timeout: 5))
    XCTAssertEqual(title.label, "The Lantern Path")

    app.buttons["nowplaying.next"].tap()
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == %@", "The Quiet Pond"), object: title)
    XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 10), .completed)

    // Next always starts the story at the beginning: read right when the title changes.
    let first = seconds(of: element(app, "nowplaying.elapsed"))
    XCTAssertLessThanOrEqual(first, 2, "next did not restart at 0:00")
    XCTAssertEqual(app.buttons["nowplaying.play"].label, "Pause", "next left playback stopped")

    // ...and it keeps playing: the clock moves on.
    let advanced = XCTNSPredicateExpectation(
      predicate: NSPredicate(block: { _, _ in self.seconds(of: self.element(app, "nowplaying.elapsed")) >= first + 3 }),
      object: nil)
    XCTAssertEqual(XCTWaiter().wait(for: [advanced], timeout: 15), .completed, "playback did not advance")
  }

  /// Started on another tab, then Home: the mini player must show as soon as a story plays,
  /// without leaving and re-entering Home.
  func testMiniPlayerShowsAfterStartingOnAnotherTab() {
    let app = launch(["-StartScreen", "family"])
    chooseListeners(app)
    let home = app.tabBars.buttons["Home"]
    XCTAssertTrue(home.waitForExistence(timeout: 10))
    XCTAssertFalse(home.isSelected, "did not start on Family")
    home.tap()
    startFirstStory(app)
    XCTAssertTrue(element(app, "mini.title").isHittable)
  }

  /// "Elapsed 0:07" -> 7.
  private func seconds(of elapsed: XCUIElement) -> Int {
    let clock = elapsed.label.replacingOccurrences(of: "Elapsed ", with: "")
    let parts = clock.split(separator: ":").compactMap { Int($0) }
    return parts.reduce(0) { $0 * 60 + $1 }
  }

  func testAccessibilityAudits() throws {
    let app = launch()
    XCTAssertTrue(app.buttons["who.tile.Ivy"].waitForExistence(timeout: 15))
    XCTAssertTrue(app.buttons["who.listen"].waitForExistence(timeout: 5))
    try audit(app, "Who's listening")

    chooseListeners(app)
    let play = app.buttons["home.continue.play"]
    XCTAssertTrue(play.waitForExistence(timeout: 10))
    waitForDisappearance(app.buttons["who.listen"])  // the cross-fade has finished
    try audit(app, "Home")

    app.tabBars.buttons["Stories"].tap()
    let tile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Test Tales'")).firstMatch
    XCTAssertTrue(tile.waitForExistence(timeout: 5))
    tile.tap()
    XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Story 1'"))
      .firstMatch.waitForExistence(timeout: 5))
    try audit(app, "Collection")

    app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Story 1'")).firstMatch.tap()
    let mini = element(app, "mini.title")
    XCTAssertTrue(mini.waitForExistence(timeout: 10))
    mini.tap()
    XCTAssertTrue(app.buttons["nowplaying.next"].waitForExistence(timeout: 5))
    XCTAssertTrue(element(app, "nowplaying.elapsed").exists)
    try audit(app, "Now Playing")
  }

  /// Types `text` into Home's search field.
  private func search(_ app: XCUIApplication, _ text: String) {
    let field = element(app, "search.field")
    XCTAssertTrue(field.waitForExistence(timeout: 10), "Home has no search field")
    field.tap()
    field.typeText(text)
  }

  /// Typing finds a story whatever the case, order or punctuation; tapping it plays it, like
  /// tapping it in its season.
  func testSearchFindsStoryAndPlaysIt() throws {
    let app = launch()
    chooseListeners(app)
    XCTAssertTrue(app.buttons["home.continue.play"].waitForExistence(timeout: 10))

    search(app, "POND, the quiet")  // other order, other case, punctuation
    let result = element(app, "search.result.tests-s1-e02")
    XCTAssertTrue(result.waitForExistence(timeout: 5), "no result for the quiet pond")
    XCTAssertTrue(result.label.contains("The Quiet Pond"), result.label)
    XCTAssertTrue(result.label.contains("Tests, season 1, story 2"), result.label)
    XCTAssertFalse(element(app, "search.result.tests-s1-e01").exists, "Lantern Path matched")
    XCTAssertFalse(app.buttons["home.continue.play"].exists, "Home is still showing")
    // The audit also reads the system keyboard (its predictions bar has unlabelled buttons).
    app.keyboards.buttons.matching(NSPredicate(format: "label ==[c] 'search'")).firstMatch.tap()
    waitForDisappearance(app.keyboards.firstMatch)
    try audit(app, "Search")

    result.tap()
    let mini = element(app, "mini.title")
    XCTAssertTrue(mini.waitForExistence(timeout: 10))
    XCTAssertTrue(mini.label.contains("The Quiet Pond"), "mini player: \(mini.label)")
  }

  /// A result resumes from the story's saved place, and tapping it with the keyboard up puts
  /// the keyboard away. "quietpond" finds "The Quiet Pond".
  func testSearchResultResumesFromSavedPlace() {
    let app = launch(["-SeedPlace"])
    let ivy = app.buttons["who.tile.Ivy"]
    XCTAssertTrue(ivy.waitForExistence(timeout: 15))
    ivy.tap()  // Ivy alone: her place is the place
    app.buttons["who.listen"].tap()
    XCTAssertTrue(app.buttons["home.continue.play"].waitForExistence(timeout: 10))

    search(app, "quietpond")
    let result = element(app, "search.result.tests-s1-e02")
    XCTAssertTrue(result.waitForExistence(timeout: 5), "no result for quietpond")
    XCTAssertTrue(
      NSPredicate(format: "label CONTAINS 'min left'").evaluate(with: result),
      "no progress on the row: \(result.label)")
    XCTAssertTrue(app.keyboards.firstMatch.exists)
    result.tap()
    waitForDisappearance(app.keyboards.firstMatch)

    let mini = element(app, "mini.title")
    XCTAssertTrue(mini.waitForExistence(timeout: 10))
    mini.tap()
    let elapsed = element(app, "nowplaying.elapsed")
    XCTAssertTrue(elapsed.waitForExistence(timeout: 5))
    XCTAssertGreaterThanOrEqual(seconds(of: elapsed), 12, "did not resume: \(elapsed.label)")
  }

  /// A query nothing matches says so kindly; clearing the field brings Home back.
  func testSearchWithNoMatchesThenClearReturnsHome() {
    let app = launch()
    chooseListeners(app)
    XCTAssertTrue(app.buttons["home.continue.play"].waitForExistence(timeout: 10))

    search(app, "zebra")
    XCTAssertTrue(element(app, "search.empty").waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["home.continue.play"].exists)

    let clear = app.buttons["search.clear"]
    XCTAssertTrue(clear.waitForExistence(timeout: 5))
    clear.tap()
    XCTAssertTrue(app.buttons["home.continue.play"].waitForExistence(timeout: 5))
    XCTAssertFalse(element(app, "search.empty").exists)
  }

  func testLargeDynamicTypeKeepsButtonsHittable() {
    let app = launch([
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
    ])
    let ivy = app.buttons["who.tile.Ivy"]
    XCTAssertTrue(ivy.waitForExistence(timeout: 15))
    ivy.tap()
    let listen = app.buttons["who.listen"]
    XCTAssertTrue(listen.isHittable, "Listen is clipped at the largest text size")
    listen.tap()

    startFirstStory(app)
    element(app, "mini.title").tap()
    let play = app.buttons["nowplaying.play"]
    XCTAssertTrue(play.waitForExistence(timeout: 5))
    XCTAssertTrue(play.isHittable, "Play is clipped at the largest text size")
  }

  /// A family store that can't be opened blocks the app with an explanation and Retry
  /// (DEBUG `-SimulateStoreFailure` fails the first open only).
  func testStoreOpenFailureShowsBlockingErrorAndRetryRecovers() {
    let app = launch(["-SimulateStoreFailure"])
    let message = element(app, "storeError.message")
    XCTAssertTrue(message.waitForExistence(timeout: 15), "no store error screen")
    XCTAssertEqual(
      message.label,
      "Your stories' places couldn't be opened. Restart the app; if this keeps happening, reinstall."
    )
    XCTAssertFalse(app.buttons["who.tile.Ivy"].exists)
    app.buttons["storeError.retry"].tap()
    XCTAssertTrue(app.buttons["who.tile.Ivy"].waitForExistence(timeout: 15), "retry did not recover")
  }
}

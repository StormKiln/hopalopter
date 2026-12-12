import XCTest

/// "Keep the next stories ready" on the Family tab, on the `-UITestFixture` library (one
/// collection of five stories, Ivy and Theo with no place yet, so the window starts at the first
/// story). What is planned is unit tested in MWPCore and MWPKit; this is what a person sees.
@MainActor
final class AutoDownloadTests: XCTestCase {
  override func setUp() {
    continueAfterFailure = false
  }

  private func launch(_ extra: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-UITestFixture", "-StartScreen", "family"] + extra
    app.launch()
    chooseListeners(app)
    return app
  }

  private func chooseListeners(_ app: XCUIApplication) {
    let ivy = app.buttons["who.tile.Ivy"]
    XCTAssertTrue(ivy.waitForExistence(timeout: 15), "Who's listening? did not appear")
    ivy.tap()
    app.buttons["who.tile.Theo"].tap()
    app.buttons["who.listen"].tap()
  }

  /// A row's switch: the row is one element, but only the switch inside it takes the tap.
  private func flip(_ row: XCUIElement) {
    row.switches.firstMatch.tap()
  }

  /// Brings the foot of the Downloads card on screen. Dragging the page does not scroll it under
  /// test, but a tap on a line of text makes the system scroll to it (and does nothing there).
  private func scrollToTheCollectionRow(_ app: XCUIApplication) {
    downloaded(app, 3).tap()
  }

  private func downloaded(_ app: XCUIApplication, _ count: Int) -> XCUIElement {
    app.staticTexts["\(count) of 5 stories downloaded"]
  }

  /// Given nobody has played anything, the first three stories download without anyone opening
  /// Downloads or asking for them.
  func testTheNextStoriesDownloadOnTheirOwn() {
    let app = launch()
    XCTAssertTrue(
      downloaded(app, 3).waitForExistence(timeout: 30), "the first three stories did not download")
    // And it stops there: the window, not the collection.
    XCTAssertFalse(downloaded(app, 4).waitForExistence(timeout: 3))
    XCTAssertFalse(app.staticTexts["downloads.autoStatus"].exists)
  }

  /// With the switch off nothing downloads; switching it on (a grown-up does) fetches the window.
  func testTheSwitchStartsAndStopsIt() {
    let app = launch(["-GrownUp", "-NoAutoDownload"])
    let toggle = app.switches["downloads.keepReady"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 10), "no switch")
    XCTAssertTrue(downloaded(app, 0).exists)
    XCTAssertFalse(
      downloaded(app, 3).waitForExistence(timeout: 3), "downloaded with the switch off")
    XCTAssertFalse(app.buttons["downloads.window.3"].exists, "the size shows with the switch off")

    flip(toggle)
    XCTAssertTrue(downloaded(app, 3).waitForExistence(timeout: 30), "switching on did not download")
    XCTAssertTrue(app.buttons["downloads.window.3"].exists)

    flip(toggle)  // off again: what is on the device stays
    XCTAssertTrue(downloaded(app, 3).exists)
  }

  /// A bigger window downloads another story, and the chosen number is marked.
  func testALargerWindowDownloadsAnotherStory() {
    let app = launch(["-GrownUp"])
    XCTAssertTrue(downloaded(app, 3).waitForExistence(timeout: 30))
    scrollToTheCollectionRow(app)
    let three = app.buttons["downloads.window.3"]
    let four = app.buttons["downloads.window.4"]
    XCTAssertTrue(three.isSelected)
    XCTAssertFalse(four.isSelected)
    four.tap()
    XCTAssertTrue(downloaded(app, 4).waitForExistence(timeout: 30), "the fourth story did not come")
    XCTAssertTrue(four.isSelected)
  }

  /// Behind the grown-up check the controls are there but cannot be changed.
  func testTheControlsWaitForTheGrownUpCheck() {
    let app = launch()
    let toggle = app.switches["downloads.keepReady"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    XCTAssertFalse(toggle.isEnabled)
    XCTAssertFalse(app.buttons["downloads.window.3"].isEnabled)
  }

  /// A nearly full disk stops it and the Downloads section says why.
  func testNotEnoughSpaceStopsItAndSaysSo() {
    let app = launch(["-LowDiskSpace"])
    XCTAssertTrue(
      app.staticTexts["Not enough free space"].waitForExistence(timeout: 15),
      "no reason shown")
    XCTAssertTrue(downloaded(app, 0).exists)
    XCTAssertFalse(downloaded(app, 3).waitForExistence(timeout: 3))
  }
}

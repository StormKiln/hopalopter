import XCTest

/// End-to-end sync against the local backend. Skipped unless `MWP_E2E=1`; run via
/// `make e2e-local`, which starts the backend, creates a family and passes the pairing link in
/// `MWP_PAIR_LINK` (xcodebuild: `TEST_RUNNER_MWP_PAIR_LINK`). Device 1 pairs with a fixture that
/// already has Ivy, Theo and a listen, plays a story from the CDN and syncs; the script then
/// checks the server. Device 2 (a fresh fixture, new code) must show the same family.
@MainActor
final class SyncEndToEndTests: XCTestCase {
  /// Device 1 plays story 2, not the first story (which is what Continue shows when nothing
  /// has been played), so device 2 showing it proves the place came from the server.
  static let story = "The Quiet Pond"

  override func setUpWithError() throws {
    continueAfterFailure = false
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["MWP_E2E"] == "1", "set MWP_E2E=1 (make e2e-local)")
  }

  private func pairLink() throws -> String {
    let link = try XCTUnwrap(
      ProcessInfo.processInfo.environment["MWP_PAIR_LINK"], "MWP_PAIR_LINK is not set")
    XCTAssertTrue(link.hasPrefix("mwp://pair?"), "not a pairing link")
    return link
  }

  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  private func wait(_ predicate: NSPredicate, for object: Any, timeout: TimeInterval) -> Bool {
    XCTWaiter().wait(
      for: [XCTNSPredicateExpectation(predicate: predicate, object: object)], timeout: timeout)
      == .completed
  }

  private func seconds(of elapsed: XCUIElement) -> Int {
    elapsed.label.replacingOccurrences(of: "Elapsed ", with: "").split(separator: ":")
      .compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
  }

  /// "Connected" is up after the automatic Join: close it.
  private func finishConnecting(_ app: XCUIApplication) {
    let done = app.buttons["connect.done"]
    XCTAssertTrue(done.waitForExistence(timeout: 30), "pairing did not finish")
    done.tap()
    XCTAssertTrue(wait(NSPredicate(format: "exists == false"), for: done, timeout: 10))
  }

  /// Taps Sync now (Family tab) and waits for the run it started to end, so everything the app
  /// has recorded so far has reached the server.
  private func syncNow(_ app: XCUIApplication) {
    app.tabBars.buttons["Family"].tap()
    let button = app.buttons["sync.syncNow"]
    XCTAssertTrue(button.waitForExistence(timeout: 10), "no Sync now: not paired?")
    XCTAssertTrue(wait(NSPredicate(format: "isEnabled == true"), for: button, timeout: 30))
    button.tap()
    let status = element(app, "sync.status")
    // The run may be over before we look; either way it must end in "Synced just now".
    _ = wait(NSPredicate(format: "label == 'Syncing…'"), for: status, timeout: 2)
    XCTAssertTrue(
      wait(NSPredicate(format: "label == 'Synced just now'"), for: status, timeout: 30),
      "sync did not finish: \(status.label)")
    XCTAssertTrue(wait(NSPredicate(format: "isEnabled == true"), for: button, timeout: 30))
  }

  func testDevice1PairsPlaysAndSyncs() throws {
    let link = try pairLink()
    let app = XCUIApplication()
    app.launchArguments = ["-UITestFixture", "-SeedListen", "-PairLink", link]
    app.launch()
    finishConnecting(app)

    app.tabBars.buttons["Stories"].tap()
    let collection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Test Tales'"))
      .firstMatch
    XCTAssertTrue(collection.waitForExistence(timeout: 20), "no collection after pairing")
    collection.tap()
    let second = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Story 2'")).firstMatch
    XCTAssertTrue(second.waitForExistence(timeout: 10), "no story 2")
    second.tap()
    let mini = element(app, "mini.title")
    XCTAssertTrue(mini.waitForExistence(timeout: 20), "story did not start (CDN stream)")
    mini.tap()
    let elapsed = element(app, "nowplaying.elapsed")
    XCTAssertTrue(elapsed.waitForExistence(timeout: 10))
    XCTAssertTrue(
      wait(
        NSPredicate(block: { _, _ in self.seconds(of: elapsed) >= 4 }), for: elapsed,
        timeout: 30),
      "playback did not advance: \(elapsed.label)")
    let pause = app.buttons["nowplaying.play"]
    XCTAssertEqual(pause.label, "Pause")
    pause.tap()
    XCTAssertTrue(
      wait(NSPredicate(format: "label == 'Play'"), for: pause, timeout: 10), "did not pause")

    // Leave Now Playing, then push everything to the server.
    let title = element(app, "nowplaying.title")
    title.swipeDown()
    XCTAssertTrue(wait(NSPredicate(format: "exists == false"), for: title, timeout: 10))
    syncNow(app)
  }

  func testDevice2ConvergesOnTheSameFamily() throws {
    let link = try pairLink()
    let app = XCUIApplication()
    app.launchArguments = ["-UITestFixture", "-NoProfiles", "-PairLink", link]
    app.launch()
    finishConnecting(app)

    // A fresh device has pulled the family's listeners: choose both and open Home.
    let ivy = app.buttons["who.tile.Ivy"]
    if ivy.waitForExistence(timeout: 20) {
      ivy.tap()
      XCTAssertTrue(app.buttons["who.tile.Theo"].exists, "Theo did not sync")
      app.buttons["who.tile.Theo"].tap()
      let listen = app.buttons["who.listen"]
      listen.tap()
      XCTAssertTrue(wait(NSPredicate(format: "exists == false"), for: listen, timeout: 10))
    } else {
      app.tabBars.buttons["Family"].tap()
      XCTAssertTrue(app.staticTexts["Ivy"].exists && app.staticTexts["Theo"].exists)
    }
    app.tabBars.buttons["Home"].firstMatch.tap()
    let play = app.buttons["home.continue.play"]
    XCTAssertTrue(play.waitForExistence(timeout: 20), "no Continue card")
    XCTAssertEqual(play.label, "Continue \(Self.story)", "different Continue story")
  }
}

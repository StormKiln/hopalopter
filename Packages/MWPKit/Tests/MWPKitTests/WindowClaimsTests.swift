import Testing

@testable import MWPKit

@Suite struct WindowClaimsTests {
  @Test func theFirstWindowKeepsTheApp() {
    var claims = WindowClaims()
    let first = claims.claim("a")
    let again = claims.claim("a")
    #expect(first && again)
  }

  @Test func aSecondWindowDoesNotGetIt() {
    var claims = WindowClaims()
    let a = claims.claim("a")
    let b = claims.claim("b")
    let aAgain = claims.claim("a")
    let bAgain = claims.claim("b")
    #expect(a && !b && aAgain && !bAgain)
  }

  @Test func theNewerWindowIsTheOneToClose() {
    var claims = WindowClaims()
    _ = claims.claim("a")
    _ = claims.claim("b")
    _ = claims.claim("c")
    claims.release("b")
    let a = claims.claim("a")
    let c = claims.claim("c")
    #expect(a && !c)
  }

  @Test func theWindowIsFreeOnceTheFirstCloses() {
    var claims = WindowClaims()
    _ = claims.claim("a")
    let b = claims.claim("b")
    claims.release("a")
    let bNow = claims.claim("b")
    #expect(!b && bNow)
  }

  @Test func releasingAnUnknownWindowChangesNothing() {
    var claims = WindowClaims()
    _ = claims.claim("a")
    claims.release("zz")
    let a = claims.claim("a")
    #expect(a)
  }

  @Test func theHolderIsTheFirstToClaimUntilItCloses() {
    var claims = WindowClaims()
    #expect(claims.primary == nil)
    _ = claims.claim("a")
    _ = claims.claim("b")
    #expect(claims.primary == "a")
    claims.release("a")
    #expect(claims.primary == "b")
    claims.release("b")
    #expect(claims.primary == nil)
  }

  /// A refused window that asks again once the first has closed is first in line: it gets the app.
  @Test func aRefusedWindowThatAsksAgainAfterTheFirstClosesGetsTheApp() {
    var claims = WindowClaims()
    _ = claims.claim("a")
    let refused = claims.claim("b")
    claims.release("a")
    let again = claims.claim("b")
    #expect(!refused)
    #expect(again)
  }

  /// A refused window whose close failed gives its claim up; with nobody else it is the app.
  @Test func aRefusedWindowThatGivesUpItsClaimLeavesTheFirstInPlace() {
    var claims = WindowClaims()
    _ = claims.claim("a")
    _ = claims.claim("b")
    claims.release("b")
    #expect(claims.primary == "a")
    claims.release("a")
    let alone = claims.claim("b")
    #expect(alone)
  }
}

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
}

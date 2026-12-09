import SwiftUI
import Testing

@testable import MWPKit

@Suite struct ContrastTests {
  private func rgb(_ c: Color) -> RGB { RGB(hexString: c.hex)! }

  private var palettes: [(String, Palette)] {
    [("morning", Theme.morning), ("night", Theme.night)]
  }

  @Test func knownRatios() {
    let black = RGB(r: 0, g: 0, b: 0)
    let white = RGB(r: 1, g: 1, b: 1)
    #expect(abs(black.contrast(with: white) - 21) < 0.001)
    #expect(abs(white.contrast(with: white) - 1) < 0.001)
  }

  /// Ink is for body text and inkSoft for secondary text: both must pass WCAG AA (4.5:1) on
  /// every background they are drawn on.
  @Test func inkAndInkSoftPassAAOnEverySurface() {
    for (name, p) in palettes {
      let surfaces = [("bg", p.bg), ("surface", p.surface), ("surface2", p.surface2)]
      for (surfaceName, surface) in surfaces {
        for (inkName, ink) in [("ink", p.ink), ("inkSoft", p.inkSoft)] {
          let ratio = rgb(ink).contrast(with: rgb(surface))
          #expect(ratio >= 4.5, "\(name) \(inkName) on \(surfaceName) is \(ratio)")
        }
      }
    }
  }

  private let tints: [RGB] = [
    RGB(r: 0, g: 0, b: 0), RGB(r: 1, g: 1, b: 1), RGB(r: 0.9, g: 0.1, b: 0.1),
    RGB(r: 0.1, g: 0.6, b: 0.2), RGB(r: 0.2, g: 0.3, b: 0.9), RGB(r: 0.95, g: 0.85, b: 0.2),
    RGB(r: 0.47, g: 0.35, b: 0.62), RGB(r: 0.5, g: 0.5, b: 0.5),
  ]

  /// Whatever the cover's average colour, the tinted page keeps ink at 4.5:1, and secondary
  /// text too (switching it to ink when inkSoft would fail).
  @Test func tintPlanKeepsTextAtAA() {
    for (name, p) in palettes {
      for tint in tints {
        let plan = TintPlan.make(
          bg: rgb(p.bg), tint: tint, ink: rgb(p.ink), inkSoft: rgb(p.inkSoft))
        let page = rgb(p.bg).blended(with: tint, opacity: plan.opacity)
        #expect(rgb(p.ink).contrast(with: page) >= 4.5, "\(name) ink, tint \(tint)")
        let secondary = plan.secondaryUsesInk ? p.ink : p.inkSoft
        #expect(rgb(secondary).contrast(with: page) >= 4.5, "\(name) secondary, tint \(tint)")
        #expect(plan.opacity <= TintPlan.preferredOpacity)
      }
    }
  }
}

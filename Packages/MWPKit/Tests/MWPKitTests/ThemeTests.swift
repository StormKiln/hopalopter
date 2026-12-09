import SwiftUI
import Testing

@testable import MWPKit

@Suite struct ThemeTests {
  @Test func morningTokens() {
    let p = Theme.morning
    #expect(p.bg.hex == "#E6EEE4")
    #expect(p.surface.hex == "#FBFDF8")
    #expect(p.surface2.hex == "#EEF4EC")
    #expect(p.ink.hex == "#1D3427")
    #expect(p.inkSoft.hex == "#4E6656")
    #expect(p.firefly.hex == "#E9A92C")
    #expect(p.berry.hex == "#A63D63")
  }

  @Test func nightTokens() {
    let p = Theme.night
    #expect(p.bg.hex == "#0E1D22")
    #expect(p.surface.hex == "#16292D")
    #expect(p.surface2.hex == "#1D3438")
    #expect(p.ink.hex == "#EAF2E3")
    #expect(p.inkSoft.hex == "#A9BDB0")
    #expect(p.firefly.hex == "#FFD35C")
    #expect(p.berry.hex == "#E583A8")
  }

  @Test func paletteFollowsScheme() {
    #expect(Theme.palette(for: .light).ink.hex == "#1D3427")
    #expect(Theme.palette(for: .dark).ink.hex == "#EAF2E3")
  }

  @Test func brandFontNames() {
    #expect(Brand.titleFont == "YoungSerif-Regular")
    #expect(Brand.bodyFont == "AtkinsonHyperlegibleNext-Regular")
    #expect(Brand.bodySemiBoldFont == "AtkinsonHyperlegibleNext-SemiBold")
    #expect(Brand.bodyBoldFont == "AtkinsonHyperlegibleNext-Bold")
    #expect(Brand.bodyFontName(for: .regular) == Brand.bodyFont)
    #expect(Brand.bodyFontName(for: .semibold) == Brand.bodySemiBoldFont)
    #expect(Brand.bodyFontName(for: .bold) == Brand.bodyBoldFont)
  }

  @Test func displayNameFallsBackWithoutInfoPlist() {
    #expect(Brand.displayName == "Magic Woods")
  }
}

@Suite struct LanternShapeTests {
  @Test func boundingBoxEqualsRect() {
    let rect = CGRect(x: 0, y: 0, width: 200, height: 300)
    let box = LanternShape().path(in: rect).boundingRect
    #expect(abs(box.minX - rect.minX) < 0.5)
    #expect(abs(box.minY - rect.minY) < 0.5)
    #expect(abs(box.maxX - rect.maxX) < 0.5)
    #expect(abs(box.maxY - rect.maxY) < 0.5)
  }

  @Test func topIsArched() {
    let path = LanternShape().path(in: CGRect(x: 0, y: 0, width: 200, height: 300))
    #expect(path.contains(CGPoint(x: 100, y: 0.5)))
    #expect(!path.contains(CGPoint(x: 1, y: 1)))
    #expect(!path.contains(CGPoint(x: 199, y: 1)))
  }

  @Test func bottomCornersRoundedBy28() {
    let path = LanternShape().path(in: CGRect(x: 0, y: 0, width: 200, height: 300))
    #expect(!path.contains(CGPoint(x: 1, y: 299)))
    #expect(path.contains(CGPoint(x: 28, y: 299)))
    #expect(path.contains(CGPoint(x: 100, y: 299)))
  }
}

import MWPKit
import SwiftUI

/// Cover art from the catalog, with a painted placeholder (a gradient from the collection's
/// accent colour, a moon and a hill) while it loads or when there is none. Fills its frame;
/// callers clip it to a shape.
struct CoverArtView: View {
  let url: URL?
  var accentHex: String?
  @State private var image: UIImage?
  @Environment(\.palette) private var palette

  init(url: URL?, accentHex: String? = nil) {
    self.url = url
    self.accentHex = accentHex
    // Synchronous cache hit: no placeholder flash when a cover was already shown.
    _image = State(initialValue: url.flatMap { ArtworkCache.shared.cachedImage(for: $0) })
  }

  var body: some View {
    ZStack {
      placeholder
      if let image {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
          .transition(.opacity)
      }
    }
    .clipped()
    .task(id: url) {
      guard let url else {
        image = nil
        return
      }
      let loaded = await ArtworkCache.shared.image(for: url)
      withAnimation(.easeOut(duration: 0.25)) { image = loaded }
    }
    .accessibilityHidden(true)
  }

  private var placeholder: some View {
    let accent = Color(hexString: accentHex) ?? Color(hex: 0x2F6B4F)
    return GeometryReader { geo in
      let w = geo.size.width
      let h = geo.size.height
      ZStack {
        LinearGradient(
          colors: [accent.shaded(0.45), accent], startPoint: .top, endPoint: .bottom)
        Circle()
          .fill(palette.firefly.opacity(0.85))
          .frame(width: w * 0.22, height: w * 0.22)
          .position(x: w * 0.74, y: h * 0.24)
        Path { p in
          p.move(to: CGPoint(x: 0, y: h * 0.62))
          p.addQuadCurve(
            to: CGPoint(x: w, y: h * 0.58), control: CGPoint(x: w * 0.5, y: h * 0.38))
          p.addLine(to: CGPoint(x: w, y: h))
          p.addLine(to: CGPoint(x: 0, y: h))
          p.closeSubpath()
        }
        .fill(accent.shaded(0.45).opacity(0.75))
      }
    }
  }
}

/// The signature arched window: content clipped to `LanternShape` with a soft drop shadow.
struct LanternWindow<Content: View>: View {
  var shadowRadius: CGFloat = 20
  var shadowY: CGFloat = 18
  @ViewBuilder let content: Content
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    content
      .clipShape(LanternShape())
      .contentShape(LanternShape())
      .shadow(
        color: (scheme == .dark ? Color.black.opacity(0.7) : Color(hex: 0x1D3427).opacity(0.35)),
        radius: shadowRadius, y: shadowY)
  }
}

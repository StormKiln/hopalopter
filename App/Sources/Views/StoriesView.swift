import MWPKit
import SwiftUI

/// Stories tab: every collection as a large art card.
struct StoriesView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("Stories")
          .font(.serif(34, .largeTitle))
          .foregroundStyle(palette.ink)
          .padding(.top, 6)
          .padding(.bottom, 18)
          .accessibilityAddTraits(.isHeader)
        if app.home.collections.isEmpty {
          Text(app.catalog.lastError ?? "No stories yet.")
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
        } else {
          CollectionGrid(tiles: app.home.collections)
        }
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 24)
      .frame(maxWidth: 900)
      .frame(maxWidth: .infinity)
    }
    .clearsMiniPlayer()
    .background(palette.bg.ignoresSafeArea())
    .rootNavigationBar()
  }
}

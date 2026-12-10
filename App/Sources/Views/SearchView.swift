import MWPKit
import SwiftUI

/// Home while the search field has a query: the matching stories as a list, or a friendly
/// "nothing found". Tapping a story plays it exactly like tapping it in its season.
struct SearchResultsView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    let rows = app.search.rows
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        if rows.isEmpty {
          NoSearchResults(query: app.search.query)
        } else {
          SectionHeader(
            title: "Stories", caption: rows.count == 1 ? "1 found" : "\(rows.count) found"
          )
          .padding(.horizontal, 6)
          LazyVStack(spacing: 0) {
            ForEach(rows) { row in
              SearchResultRow(row: row)
            }
          }
        }
      }
      .padding(.horizontal, 14)
      .padding(.bottom, 24)
      .frame(maxWidth: 820)
      .frame(maxWidth: .infinity)
    }
    .scrollDismissesKeyboard(.interactively)
    .background(palette.bg.ignoresSafeArea())
  }
}

private struct SearchResultRow: View {
  let row: SearchRow
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize
  /// The cover grows a little with Dynamic Type, so a row's text and art stay in proportion.
  @ScaledMetric(relativeTo: .body) private var artSize = 64.0

  var body: some View {
    Button {
      Task { await app.play(row.id) }
    } label: {
      // At accessibility sizes the text needs the full width: the cover sits above it.
      let layout =
        typeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
      layout {
        CoverArtView(url: row.artworkURL, accentHex: row.accentHex)
          .frame(width: cover, height: cover)
          .clipShape(RoundedRectangle(cornerRadius: 16))
        VStack(alignment: .leading, spacing: 4) {
          Text(row.title)
            .font(.sans(17, .bold, .headline))
            .foregroundStyle(row.isNowPlaying ? palette.berry : palette.ink)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
          Text(row.place)
            .font(.sans(14, .regular, .subheadline))
            .foregroundStyle(palette.inkSoft)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
          HStack(spacing: 8) {
            if let left = row.remainingText {
              ProgressTrack(progress: row.progress).frame(width: 70, height: 4)
              Text(left)
            } else {
              Text(row.durationText)
            }
            ListenDotsView(dots: row.dots)
          }
          .font(.sans(13, .regular, .footnote))
          .foregroundStyle(palette.inkSoft)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.vertical, 10)
      .padding(.horizontal, 6)
      .frame(minHeight: 64)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
    // Saved places and listen counts load as the row appears, and again when anything changes.
    .task(id: app.modelsVersion) { await app.search.loadPlace(for: row.id) }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityText)
    .accessibilityHint("Plays this story")
    .accessibilityAddTraits(row.isNowPlaying ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("search.result.\(row.id)")
  }

  /// The cover's side: scaled a little with text, and a modest fixed size at accessibility sizes.
  private var cover: CGFloat { typeSize.isAccessibilitySize ? 96 : min(artSize, 84) }

  private var accessibilityText: String {
    var parts = [row.title, row.place, row.remainingText ?? row.durationText]
    parts += app.heardPhrases(for: row.dots)
    if row.isNowPlaying { parts.append("Now playing") }
    return parts.joined(separator: ", ")
  }
}

/// Nothing matched: a quiet moon and a nudge to try another word.
private struct NoSearchResults: View {
  let query: String
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "moon.stars.fill")
        .font(.system(size: 44))
        .foregroundStyle(palette.firefly)
        .padding(.bottom, 4)
        .accessibilityHidden(true)
      Text("No stories found")
        .font(.serif(24, .title2))
        .foregroundStyle(palette.ink)
        .multilineTextAlignment(.center)
        .accessibilityAddTraits(.isHeader)
      Text(
        "Nothing is called \u{201C}\(query.trimmingCharacters(in: .whitespaces))\u{201D}. Try a different word, or just part of the name."
      )
      .font(.sans(17))
      .foregroundStyle(palette.inkSoft)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity)
    .padding(.top, 72)
    .padding(.horizontal, 20)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("search.empty")
  }
}

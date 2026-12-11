import MWPKit
import SwiftUI

/// The search field under Home's greeting: a quiet surface capsule like the other cards, with
/// the big round microphone at its end for children who can't type.
struct StorySearchField: View {
  @Binding var text: String
  var focused: FocusState<Bool>.Binding
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(palette.inkSoft)
        .accessibilityHidden(true)
      TextField(
        "Search stories", text: $text,
        prompt: Text("Search stories").foregroundStyle(palette.inkSoft),
        axis: .vertical
      )
      // A long query wraps (to three lines) rather than scrolling out of sight.
      .lineLimit(1...3)
      .font(.sans(17, .regular, .body))
      .foregroundStyle(palette.ink)
      .focused(focused)
      .submitLabel(.search)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .onSubmit { focused.wrappedValue = false }
      // A field that wraps takes Return as a new line: treat it as the search key instead.
      .onChange(of: text) { _, new in
        guard new.contains("\n") else { return }
        text = new.replacingOccurrences(of: "\n", with: "")
        focused.wrappedValue = false
      }
      .accessibilityAddTraits(.isSearchField)
      .accessibilityIdentifier("search.field")
      if !text.isEmpty && !app.voice.state.isActive {
        Button {
          text = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 20))
            .foregroundStyle(palette.inkSoft)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
        .accessibilityIdentifier("search.clear")
      }
      MicButton { focused.wrappedValue = false }
    }
    .padding(.leading, 16)
    .padding(.trailing, 6)
    .padding(.vertical, 6)
    .frame(minHeight: 64)
    .background(Capsule().fill(palette.surface))
    .overlay(Capsule().strokeBorder(palette.line, lineWidth: 1))
    .contentShape(Capsule())
    .onTapGesture { focused.wrappedValue = true }
  }
}

/// What Home shows below the field while it has a query: the matching stories as a list, or a
/// friendly "nothing found". Tapping a story plays it exactly like tapping it in its season.
struct SearchResults: View {
  /// Called when a story is tapped, to put the keyboard away.
  let dismissKeyboard: () -> Void
  @Environment(AppContainer.self) private var app

  var body: some View {
    let rows = app.search.rows
    if rows.isEmpty {
      // While the microphone is still on, "nothing found" for half a word would only flicker.
      if !app.voice.state.isActive {
        NoSearchResults(query: app.search.query, fromVoice: app.search.isVoiceQuery)
      }
    } else {
      SectionHeader(title: "Stories", caption: rows.count == 1 ? "1 found" : "\(rows.count) found")
      if app.search.isVoiceQuery {
        // Spoken: big covers a child who can't read the list can pick from.
        VoiceResultsGrid(rows: rows, dismissKeyboard: dismissKeyboard)
      } else {
        LazyVStack(spacing: 0) {
          ForEach(rows) { row in
            SearchResultRow(row: row, dismissKeyboard: dismissKeyboard)
          }
        }
      }
    }
  }
}

private struct SearchResultRow: View {
  let row: SearchRow
  let dismissKeyboard: () -> Void
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize
  /// The cover grows a little with Dynamic Type, so a row's text and art stay in proportion.
  @ScaledMetric(relativeTo: .body) private var artSize = 64.0

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The heart is its own button beside the row's, so tapping it never starts the story.
      HStack(spacing: 0) {
        playButton
        HeartButton(episodeId: row.id, fillsHeight: true, identifier: "search.heart.\(row.id)")
      }
      if let description = row.description {
        StoryDescriptionView(
          description: description, identifier: "search.description.\(row.id)", onPlay: play)
          .padding(.leading, typeSize.isAccessibilitySize ? 0 : cover + 14)
          .padding(.bottom, 10)
      }
    }
    .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
    // Saved places and listen counts load as the row appears, and again when anything changes.
    .task(id: app.modelsVersion) { await app.search.loadPlace(for: row.id) }
  }

  private func play() {
    dismissKeyboard()
    // Playing takes the audio session: the microphone must be put away first.
    Task {
      await app.voice.cancel()
      await app.play(row.id)
    }
  }

  private var playButton: some View {
    Button(action: play) {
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
      .padding(.top, 10)
      .padding(.bottom, row.description == nil ? 10 : 2)
      .frame(minHeight: 64)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityText)
    .accessibilityHint("Plays this story")
    .accessibilityAddTraits(row.isNowPlaying ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier("search.result.\(row.id)")
    .heartAction(row.id)
  }

  /// The cover's side: scaled a little with text, and a modest fixed size at accessibility sizes.
  private var cover: CGFloat { typeSize.isAccessibilitySize ? 96 : min(artSize, 84) }

  private var accessibilityText: String {
    var parts = [row.title, row.spokenPlace, row.remainingText ?? row.durationText]
    parts += app.heardPhrases(for: row.dots)
    let heart = app.hearts.heart(for: row.id)
    if heart.fill != .empty { parts.append(heart.value) }
    if row.isNowPlaying { parts.append("Now playing") }
    return parts.joined(separator: ", ")
  }
}

/// Nothing matched: a quiet moon and a nudge to try another word.
private struct NoSearchResults: View {
  let query: String
  var fromVoice = false
  @Environment(\.palette) private var palette

  /// A long query is cut so the message stays short.
  private var shownQuery: String {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.count > 40 ? String(trimmed.prefix(40)) + "\u{2026}" : trimmed
  }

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
        fromVoice
          ? "I heard \u{201C}\(shownQuery)\u{201D}, but no story is called that. Tap the microphone and try again."
          : "Nothing is called \u{201C}\(shownQuery)\u{201D}. Try a different word, or just part of the name."
      )
      .font(.sans(17))
      .foregroundStyle(palette.inkSoft)
      .multilineTextAlignment(.center)
      .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity)
    .padding(.top, 56)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("search.empty")
  }
}

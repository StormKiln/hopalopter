import MWPCore
import MWPKit
import SwiftUI

/// A collection: blurred art header with the lantern cover, season chips, then its stories.
/// "Go to Season" asks its model for a season and a story; the story is scrolled to.
struct CollectionView: View {
  let collectionId: String
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  /// On screen now (a tab or the sidebar can leave it alive but hidden): only then does it scroll.
  @State private var isVisible = false

  var body: some View {
    let model = app.collectionModel(collectionId)
    let collection = app.catalog.index?.collection(collectionId)
    ScrollViewReader { proxy in
      ScrollView {
        content(model, collection)
      }
      .clearsMiniPlayer()
      // Scrolls to the story asked for once it is among the rows (its season may still be
      // loading). The request is spent only after the scroll has run: a task that is cancelled
      // first (the screen went away) leaves it for the next one.
      .task(id: isVisible ? revealTarget(model) : nil) {
        guard let target = isVisible ? revealTarget(model) : nil else { return }
        // A lazy stack knows only the rows it has built: let it lay them out.
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled else { return }
        proxy.scrollTo(target.episodeId, anchor: .center)
        model.revealed(target)
      }
    }
    .ignoresSafeArea(edges: .top)
    .background(palette.bg.ignoresSafeArea())
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.hidden, for: .navigationBar)
    .onAppear {
      isVisible = true
      model.screenDidAppear()
    }
    .onDisappear {
      isVisible = false
      model.screenDidDisappear()
    }
    .task(id: app.modelsVersion) { await model.refresh() }
  }

  /// The pending request to scroll, once its story is in the shown season.
  private func revealTarget(_ model: CollectionModel) -> CollectionModel.Reveal? {
    guard let reveal = model.reveal, model.rows.contains(where: { $0.id == reveal.episodeId })
    else { return nil }
    return reveal
  }

  private func content(_ model: CollectionModel, _ collection: StoryCollection?) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      CollectionHero(model: model, accentHex: collection?.accentColor, byline: byline(model))
      SeasonChips(model: model)
      LazyVStack(spacing: 0) {
        ForEach(model.rows) { row in
          StoryRowView(row: row).id(row.id)
        }
      }
      .padding(.horizontal, 14)
      .padding(.bottom, 24)
      .frame(maxWidth: 820)
      .frame(maxWidth: .infinity, alignment: .leading)
      if model.rows.isEmpty, model.selectedSeason != nil {
        Text("Stories for this season appear here once they're added.")
          .font(.sans(17))
          .foregroundStyle(palette.inkSoft)
          .padding(20)
      }
    }
  }

  /// "2 seasons, downloaded" / "2 seasons, downloading" / "2 seasons".
  private func byline(_ model: CollectionModel) -> String {
    let n = model.seasons.count
    let seasons = n == 1 ? "1 season" : "\(n) seasons"
    guard let index = app.catalog.index else { return seasons }
    let ids = index.seasons(inCollection: collectionId).flatMap {
      index.episodes(inSeason: $0.id).map(\.id)
    }
    let states = ids.map { app.downloads.state[$0] }
    if !ids.isEmpty, states.allSatisfy({ $0 == .done }) { return "\(seasons), downloaded" }
    if states.contains(where: {
      if case .downloading = $0 { return true }
      return $0 == .queued
    }) {
      return "\(seasons), downloading"
    }
    return seasons
  }
}

private struct CollectionHero: View {
  let model: CollectionModel
  let accentHex: String?
  let byline: String
  @Environment(\.palette) private var palette

  var body: some View {
    ZStack(alignment: .bottomLeading) {
      // Blurred backdrop of the cover, fading into the page.
      CoverArtView(url: model.artworkURL, accentHex: accentHex)
        .frame(height: 340)
        .blur(radius: 28)
        .saturation(1.2)
        .opacity(0.9)
        .frame(height: 300, alignment: .top)
        .clipped()
      LinearGradient(
        stops: [.init(color: .clear, location: 0.3), .init(color: palette.bg, location: 1)],
        startPoint: .top, endPoint: .bottom)

      HStack(alignment: .bottom, spacing: 16) {
        LanternWindow(shadowRadius: 18, shadowY: 14) {
          CoverArtView(url: model.artworkURL, accentHex: accentHex)
            .frame(width: 120, height: 120)
        }
        VStack(alignment: .leading, spacing: 6) {
          Text(model.title)
            .font(.serif(26, .title))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("collection.title")
          Text(byline)
            .font(.sans(14, .regular, .subheadline))
            .foregroundStyle(palette.inkSoft)
        }
        .padding(.bottom, 4)
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 16)
    }
    .frame(height: 300)
    .frame(maxWidth: .infinity)
  }
}

private struct SeasonChips: View {
  let model: CollectionModel
  @Environment(\.palette) private var palette

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(model.seasons) { chip in
            let on = chip.id == model.selectedSeasonId
            Button {
              withAnimation(.snappy) { model.selectSeason(chip.id) }
            } label: {
              Text(chip.title)
                .font(.sans(15, .semibold, .subheadline))
                .foregroundStyle(on ? palette.surface : palette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(Capsule().fill(on ? palette.ink : palette.surface))
                .contentShape(Capsule())
            }
            .buttonStyle(SquishButtonStyle())
            .accessibilityAddTraits(on ? .isSelected : [])
            .id(chip.id)
          }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 14)
      }
      .onChange(of: model.selectedSeasonId) { _, id in
        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
      }
    }
    .sensoryFeedback(.selection, trigger: model.selectedSeasonId)
  }
}

private struct StoryRowView: View {
  let row: StoryRow
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  /// The width of the story number's column, which the description lines up under the title with.
  @ScaledMetric(relativeTo: .title3) private var numberWidth = 34.0

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The heart is its own button beside the row's, so tapping it never starts the story.
      HStack(spacing: 0) {
        playButton
        HeartButton(episodeId: row.id, fillsHeight: true, identifier: "story.heart.\(row.id)")
      }
      if let description = row.description {
        StoryDescriptionView(
          description: description, identifier: "story.description.\(row.id)",
          onPlay: { Task { await app.play(row.id) } }
        )
        // Under the title: the row's side padding, the number's column and the gap after it.
        .padding(.leading, 8 + numberWidth + 12)
        .padding(.trailing, 8)
        .padding(.bottom, 10)
      }
    }
    .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
  }

  private var playButton: some View {
    Button {
      Task { await app.play(row.id) }
    } label: {
      HStack(alignment: .center, spacing: 12) {
        Text("\(row.number)")
          .font(.serif(20, .title3))
          .foregroundStyle(row.isNowPlaying ? palette.berry : palette.inkSoft)
          .frame(minWidth: numberWidth)
          .monospacedDigit()
        VStack(alignment: .leading, spacing: 5) {
          Text(row.title)
            .font(.sans(16, .bold, .callout))
            .foregroundStyle(row.isNowPlaying ? palette.berry : palette.ink)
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
        DownloadIcon(state: row.download)
      }
      .padding(.top, 12)
      .padding(.bottom, row.description == nil ? 12 : 4)
      .padding(.leading, 8)
      .padding(.trailing, 4)
      .frame(minHeight: 56)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityText)
    .accessibilityHint("Plays this story")
    .accessibilityAddTraits(row.isNowPlaying ? [.isButton, .isSelected] : .isButton)
    .heartAction(row.id)
  }

  private var accessibilityText: String {
    var parts = ["Story \(row.number), \(row.title)", row.remainingText ?? row.durationText]
    parts += app.heardPhrases(for: row.dots)
    let heart = app.hearts.heart(for: row.id)
    if heart.fill != .empty { parts.append(heart.value) }
    switch row.download {
    case .done: parts.append("Downloaded")
    case .downloading, .queued: parts.append("Downloading")
    default: break
    }
    if row.isNowPlaying { parts.append("Now playing") }
    return parts.joined(separator: ", ")
  }
}

struct ProgressTrack: View {
  let progress: Double
  var fill: Color?
  @Environment(\.palette) private var palette

  var body: some View {
    GeometryReader { geo in
      ZStack(alignment: .leading) {
        Capsule().fill(palette.line)
        Capsule().fill(fill ?? palette.firefly)
          .frame(width: geo.size.width * min(1, max(0, progress)))
      }
    }
  }
}

struct ListenDotsView: View {
  let dots: [ListenDots]

  var body: some View {
    HStack(spacing: 3) {
      ForEach(dots) { group in
        let color = (Color(hexString: group.colorHex) ?? .gray).dotTone()
        ForEach(0..<group.count, id: \.self) { _ in
          Circle().fill(color).frame(width: 9, height: 9)
        }
      }
    }
  }
}

private struct DownloadIcon: View {
  let state: DownloadState?
  @Environment(\.palette) private var palette

  var body: some View {
    Group {
      switch state {
      case .done:
        Image(systemName: "checkmark.circle")
      case .downloading(let p):
        ZStack {
          Circle().stroke(palette.line, lineWidth: 2)
          Circle().trim(from: 0, to: max(0.04, p))
            .stroke(palette.inkSoft, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(-90))
        }
        .frame(width: 18, height: 18)
        .animation(.linear, value: p)
      case .queued:
        Image(systemName: "arrow.down.circle").opacity(0.5)
      case .failed:
        Image(systemName: "exclamationmark.circle")
      case nil:
        Color.clear
      }
    }
    .font(.system(size: 20, weight: .regular))
    .foregroundStyle(palette.inkSoft)
    .frame(width: 24, height: 24)
  }
}

import MWPCore
import MWPKit
import SwiftUI

/// A story's description under its title: two lines, with "More" to read the rest in place and
/// "Less" to fold it again. The control only appears when something is cut. It is separate from
/// the row's play button, and tapping it never starts the story; tapping the text does, like
/// anywhere else on the row.
///
/// A story found through its description shows the stretch around the matched word, which is
/// marked (bold, on a soft firefly wash); expanding shows the whole description, the word still
/// marked.
struct StoryDescriptionView: View {
  let description: StoryDescription
  /// Prefix of the accessibility identifiers: `<id>.text` and `<id>.toggle`.
  let identifier: String
  /// What tapping the text does: play the story, like the rest of its row. Nil where the story
  /// is already playing (Now Playing): the text is then plain text.
  let onPlay: (() -> Void)?
  /// Where the text and the More/Less control sit: leading in a list, centred under Now
  /// Playing's title.
  let alignment: HorizontalAlignment
  private let fontSize: CGFloat = 14
  private let collapsedLines = 2

  @Environment(\.palette) private var palette
  /// Now Playing's secondary text colour (kept readable on the art's tint); unset in lists.
  @Environment(\.nowPlayingSecondary) private var secondary
  @State private var isExpanded: Bool
  /// The height of the whole description, and of what shows while collapsed: when they differ,
  /// something is cut and the control is needed.
  @State private var fullHeight: CGFloat = 0
  @State private var collapsedHeight: CGFloat = 0

  init(
    description: StoryDescription, identifier: String, alignment: HorizontalAlignment = .leading,
    onPlay: (() -> Void)?
  ) {
    self.description = description
    self.identifier = identifier
    self.alignment = alignment
    self.onPlay = onPlay
    #if DEBUG
      // Screenshots: `-ExpandDescription <episode id>` starts that story's description open.
      let args = ProcessInfo.processInfo.arguments
      let open = args.firstIndex(of: "-ExpandDescription").flatMap {
        ($0 + 1 < args.count ? args[$0 + 1] : nil)
      }
      _isExpanded = State(initialValue: open.map { identifier.hasSuffix(".\($0)") } ?? false)
    #else
      _isExpanded = State(initialValue: false)
    #endif
  }

  private var font: Font { .sans(fontSize, .regular, .subheadline) }
  private var canExpand: Bool { fullHeight > collapsedHeight + 1 }
  private var textAlignment: TextAlignment { alignment == .center ? .center : .leading }
  private var frameAlignment: Alignment { alignment == .center ? .center : .leading }
  private var textColor: Color { secondary ?? palette.inkSoft }

  var body: some View {
    VStack(alignment: alignment, spacing: 0) {
      Text(attributed(isExpanded ? description.expanded : description.collapsed))
        .font(font)
        .foregroundStyle(textColor)
        .lineLimit(isExpanded ? nil : collapsedLines)
        .multilineTextAlignment(textAlignment)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        // The two measuring copies: unseen, and never read out.
        .background(alignment: .topLeading) {
          Text(attributed(description.expanded))
            .font(font)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .onGeometryChange(for: CGFloat.self) {
              $0.size.height
            } action: {
              fullHeight = $0
            }
          Text(attributed(description.collapsed))
            .font(font)
            .lineLimit(collapsedLines)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .onGeometryChange(for: CGFloat.self) {
              $0.size.height
            } action: {
              collapsedHeight = $0
            }
        }
        // A tap on the text plays the story, like the rest of the row. The tap area is a hidden
        // layer, so the text stays plain text (not a small button) for VoiceOver and the audit;
        // the row's own play button is how VoiceOver plays.
        .overlay {
          if let onPlay {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: onPlay)
              .accessibilityHidden(true)
          }
        }
        .accessibilityLabel(description.text)
        .accessibilityIdentifier("\(identifier).text")
      if canExpand {
        Button {
          withAnimation(.snappy) { isExpanded.toggle() }
        } label: {
          Text(isExpanded ? "Less" : "More")
            .font(.sans(fontSize, .bold, .subheadline))
            .foregroundStyle(palette.berry)
            .frame(minWidth: 44, minHeight: 44, alignment: frameAlignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The 44 pt target without the 44 pt of empty space under a two-line description.
        .padding(.vertical, -8)
        // VoiceOver reads the whole description, so there is nothing to expand for it.
        .accessibilityHidden(true)
      }
    }
  }

  private func attributed(_ segments: [DescriptionSegment]) -> AttributedString {
    var result = AttributedString()
    for segment in segments {
      var run = AttributedString(segment.text)
      if segment.isMatch {
        run.font = .sans(fontSize, .bold, .subheadline)
        run.foregroundColor = palette.ink
        run.backgroundColor = palette.firefly.opacity(0.35)
      }
      result += run
    }
    return result
  }
}

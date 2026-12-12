import SwiftUI

/// The banner for a story that could not start or play (the engine's `lastError`): it slides in
/// at the top for a few seconds, is read out once, goes when tapped, and goes when a story starts.
/// Shared by the main screens and the kid screen. `topPadding` clears whatever is pinned there.
private struct EngineNotice: ViewModifier {
  let topPadding: CGFloat
  @Environment(AppContainer.self) private var app
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The banner's text, with the engine's error count so a repeated message shows again.
  @State private var notice: Notice?
  private struct Notice: Equatable {
    var text: String
    var count: Int
  }

  func body(content: Content) -> some View {
    content
      .overlay(alignment: .top) {
        if let notice {
          NoticeBanner(text: notice.text)
            .padding(.horizontal, 20)
            .padding(.top, topPadding)
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .onTapGesture { self.notice = nil }
            .accessibilityAddTraits(.isStaticText)
        }
      }
      .onChange(of: app.engine.errorCount) { _, count in
        guard let error = app.engine.lastError else { return }
        withAnimation { notice = Notice(text: error, count: count) }
        AccessibilityNotification.Announcement(error).post()
      }
      .onChange(of: app.engine.lastError) { _, error in
        if error == nil { withAnimation { notice = nil } }  // a story started
      }
      .task(id: notice) {
        guard notice != nil else { return }
        try? await Task.sleep(for: .seconds(4))
        withAnimation { notice = nil }
      }
  }
}

extension View {
  func engineNotice(topPadding: CGFloat = 8) -> some View {
    modifier(EngineNotice(topPadding: topPadding))
  }
}

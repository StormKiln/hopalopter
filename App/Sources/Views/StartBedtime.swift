import MWPKit
import SwiftUI

/// "Start bedtime" under the Continue card: one tap plays the listeners' Continue story and sets
/// the sleep timer to the Bedtime count (2 until changed), and a menu beside it opens the Bedtime
/// sheet that sets the count. Both are at least 56 pt tall (more at larger text sizes) and wrap
/// or stack instead of being cut. Nothing is drawn when `HomeModel.startBedtimeButton` is nil.
struct StartBedtimeControls: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 56
  @State private var showingSheet = false

  var body: some View {
    if let button = app.home.startBedtimeButton {
      // At accessibility text sizes the menu goes under the button, so neither is squeezed.
      let layout =
        typeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        : AnyLayout(HStackLayout(spacing: 10))
      layout {
        start(button)
        // Kid mode has no Home, so this is never on screen then; a child still must not reach
        // the Bedtime sheet, which has no grown-up check of its own.
        if !app.selection.kidMode.isOn { options }
      }
      .padding(.top, 14)
      .sheet(isPresented: $showingSheet) {
        BedtimeSheet()
          // Full height: a medium sheet is drawn about 4% smaller (the 56 pt buttons measure
          // 53.8 pt), and at accessibility text sizes the content wants the room.
          .presentationDetents([.large])
          .presentationDragIndicator(.visible)
      }
    }
  }

  private func start(_ button: StartBedtimeButton) -> some View {
    Button {
      Task { await app.startBedtime() }
    } label: {
      HStack(spacing: 12) {
        Image(systemName: "moon.stars.fill")
          .font(.title3.weight(.semibold))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 0) {
          Text(button.label)
            .font(.sans(17, .bold, .headline))
          Text(button.detail)
            .font(.sans(14, .regular, .subheadline))
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }
      // Same pairing as the primary pill: the page colour on ink.
      .foregroundStyle(palette.surface)
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
      .background(Capsule().fill(palette.ink))
      .contentShape(Capsule())
    }
    .buttonStyle(SquishButtonStyle())
    // Disabled: dimmed as Listen is, and VoiceOver reads the hint that says what to do first.
    .disabled(!button.isEnabled)
    .opacity(button.isEnabled ? 1 : 0.4)
    .accessibilityLabel(button.label)
    .accessibilityValue(button.detail)
    .accessibilityHint(button.hint)
    .accessibilityIdentifier("home.bedtime.start")
  }

  /// The menu beside the button: its one item opens the Bedtime sheet.
  private var options: some View {
    Menu {
      Button {
        showingSheet = true
      } label: {
        Label("Bedtime settings", systemImage: "slider.horizontal.3")
      }
      .accessibilityIdentifier("home.bedtime.settings")
    } label: {
      Image(systemName: "ellipsis")
        .font(.title3.weight(.semibold))
        .foregroundStyle(palette.ink)
        .frame(minWidth: min(minHeight, 72), minHeight: min(minHeight, 72))
        .background(Circle().fill(palette.surface))
        .overlay(Circle().strokeBorder(palette.ink, lineWidth: 1.5))
        .contentShape(Circle())
    }
    .accessibilityLabel("Bedtime options")
    .accessibilityHint("Opens the Bedtime settings")
    .accessibilityIdentifier("home.bedtime.options")
  }
}

/// The "Bedtime" sheet: how many stories "Start bedtime" plays, and the Spotify link to open
/// for after them (`AfterBedtimeSection`). Kept on this device only.
struct BedtimeSheet: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 56

  var body: some View {
    let home = app.home
    let count = home.bedtimeStories
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("Bedtime")
          .font(.serif(34, .largeTitle))
          .foregroundStyle(palette.ink)
          .padding(.top, 24)
          .padding(.bottom, 6)
          .accessibilityAddTraits(.isHeader)
        Text("Start bedtime plays this many stories, then stops. Kept on this device.")
          .font(.sans(17))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.bottom, 24)

        let layout =
          typeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
          if typeSize.isAccessibilitySize {
            countText(count, home)
            HStack(spacing: 14) {
              fewer(count, home)
              more(count, home)
            }
          } else {
            fewer(count, home)
            countText(count, home)
            more(count, home)
          }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 28).fill(palette.surface))
        .padding(.bottom, 24)

        AfterBedtimeSection()

        Button {
          dismiss()
        } label: {
          Text("Done")
            .font(.sans(20, .bold, .title3))
            .foregroundStyle(palette.surface)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .padding(.horizontal, 20)
            .background(Capsule().fill(palette.ink))
            .contentShape(Capsule())
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityIdentifier("bedtime.done")
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 24)
      .frame(maxWidth: 560, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    .background(palette.bg.ignoresSafeArea())
  }

  private func fewer(_ count: Int, _ home: HomeModel) -> some View {
    step(
      "minus", label: "Fewer stories", id: "bedtime.fewer",
      enabled: count > HomeModel.bedtimeStoryRange.lowerBound
    ) { home.setBedtimeStories(count - 1) }
  }

  private func more(_ count: Int, _ home: HomeModel) -> some View {
    step(
      "plus", label: "More stories", id: "bedtime.more",
      enabled: count < HomeModel.bedtimeStoryRange.upperBound
    ) { home.setBedtimeStories(count + 1) }
  }

  /// The count, one adjustable element for VoiceOver (swipe up or down to change it).
  private func countText(_ count: Int, _ home: HomeModel) -> some View {
    VStack(spacing: 0) {
      Text("\(count)")
        .font(.serif(44, .largeTitle))
        .foregroundStyle(palette.ink)
      Text(count == 1 ? "story" : "stories")
        .font(.sans(17, .regular, .body))
        .foregroundStyle(palette.inkSoft)
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Stories")
    .accessibilityValue("\(count)")
    .accessibilityIdentifier("bedtime.count")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: home.setBedtimeStories(count + 1)
      case .decrement: home.setBedtimeStories(count - 1)
      @unknown default: break
      }
    }
  }

  private func step(
    _ symbol: String, label: String, id: String, enabled: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.title2.weight(.bold))
        .foregroundStyle(palette.surface)
        .frame(minWidth: min(minHeight, 72), minHeight: min(minHeight, 72))
        .background(Circle().fill(palette.ink))
        .contentShape(Circle())
    }
    .buttonStyle(SquishButtonStyle())
    .disabled(!enabled)
    .opacity(enabled ? 1 : 0.4)
    .accessibilityLabel(label)
    .accessibilityIdentifier(id)
  }
}

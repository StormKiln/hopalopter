import MWPCore
import MWPKit
import SwiftUI

/// "Who's listening?": big picture tiles, several can be lit at once, one Listen button.
struct WhoListeningView: View {
  /// Called after Listen (dismisses the sheet or leaves the launch screen).
  var onListen: () -> Void
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var addingProfile = false
  @State private var noticeGate = GrownUpGate()

  private let columns = [GridItem(.flexible(), spacing: 18), GridItem(.flexible(), spacing: 18)]

  var body: some View {
    let who = app.who
    VStack(alignment: .leading, spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          Text("Who's listening?")
            .font(.serif(34, .largeTitle))
            .foregroundStyle(palette.ink)
            .padding(.top, 18)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
          if app.selection.kidMode.removedNoticePending {
            // Stays until a grown-up holds it (not when the screen closes): a child who gets
            // here cannot clear it. Its own gate, so it unlocks nothing else.
            GrownUpCard(gate: $noticeGate)
              .accessibilityIdentifier("who.kidModeRemoved")
              .grownUpHold(
                $noticeGate, copy: Self.noticeCopy(noticeGate),
                onUnlocked: { app.selection.kidMode.acknowledgeRemoved() }
              )
              .padding(.bottom, 12)
          }
          Text("Tap everyone who's here. Their places and story counts move together.")
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 20)
          LazyVGrid(columns: columns, spacing: 18) {
            ForEach(who.profiles) { profile in
              ListenerTile(profile: profile, isOn: who.isSelected(profile.id)) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                  who.toggle(profile.id)
                }
              }
            }
          }
          AddSomeoneTile { addingProfile = true }
            .padding(.top, 18)
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .scrollBounceBehavior(.basedOnSize)

      Button {
        // Closing the chooser applies the selection (`onDisappear`), exactly once.
        onListen()
      } label: {
        Text(who.buttonTitle)
          .font(.sans(20, .bold, .title3))
          .foregroundStyle(palette.surface)
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity, minHeight: 64)
          .padding(.horizontal, 20)
          .background(Capsule().fill(palette.ink))
          .contentShape(Capsule())
      }
      .buttonStyle(SquishButtonStyle())
      .accessibilityIdentifier("who.listen")
      // Grows with Dynamic Type but stops short of hiding the tiles above it.
      .dynamicTypeSize(...DynamicTypeSize.accessibility1)
      .disabled(!who.canListen)
      .opacity(who.canListen ? 1 : 0.4)
      .frame(maxWidth: 560)
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 24)
      .padding(.bottom, 16)
      .sensoryFeedback(.success, trigger: who.selectedProfiles.count)
    }
    .background(palette.bg.ignoresSafeArea())
    // In a sheet: can't be swiped away with nobody selected.
    .interactiveDismissDisabled(!who.canListen)
    .onAppear { app.beginChoosingListeners() }
    .onDisappear { app.endChoosingListeners() }
    .sheet(isPresented: $addingProfile) {
      ProfileEditorView(mode: .add) { created in
        if let created, !who.isSelected(created.id) { who.toggle(created.id) }
      }
    }
  }
}

extension WhoListeningView {
  /// "The listener for kid mode was removed", dismissed by the shared hold.
  fileprivate static func noticeCopy(_ gate: GrownUpGate) -> GrownUpCopy {
    GrownUpCopy(
      lockedTitle: KidModeState.removedMessage, unlockedTitle: KidModeState.removedMessage,
      lockedHint: "Press and hold here for \(GrownUpGate.spoken(gate.holdDuration)) to dismiss this.",
      unlockedHint: "", actionName: "Dismiss notice", confirmTitle: "Dismiss this notice?",
      confirmMessage: "Only a grown-up should do this.", confirmButton: "Dismiss",
      unlockedAnnouncement: "Notice dismissed", lockedAnnouncement: "")
  }
}

private struct ListenerTile: View {
  let profile: Profile
  let isOn: Bool
  let toggle: () -> Void
  @Environment(\.palette) private var palette

  var body: some View {
    Button(action: toggle) {
      VStack(spacing: 10) {
        AvatarView(
          symbol: profile.avatar.symbol, colorHex: profile.avatar.colorHex, size: 72,
          ringWidth: 0)
        Text(profile.name)
          .font(.sans(19, .bold, .title3))
          .foregroundStyle(palette.ink)
          .lineLimit(2)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .padding(.top, 14)
      .padding(.bottom, 12)
      .padding(.horizontal, 10)
      .background(RoundedRectangle(cornerRadius: 28).fill(palette.surface))
      .overlay(
        RoundedRectangle(cornerRadius: 28)
          .strokeBorder(isOn ? palette.firefly : .clear, lineWidth: 3)
      )
      .background(
        RoundedRectangle(cornerRadius: 34)
          .fill(isOn ? palette.fireflyGlow : .clear)
          .padding(-6)
      )
      .contentShape(RoundedRectangle(cornerRadius: 28))
    }
    .buttonStyle(SquishButtonStyle(scale: 0.97))
    .accessibilityLabel(profile.name)
    .accessibilityIdentifier("who.tile.\(profile.name)")
    .accessibilityAddTraits(isOn ? [.isSelected] : [])
    .accessibilityHint(isOn ? "Listening. Tap to leave out." : "Tap if listening.")
    .sensoryFeedback(.selection, trigger: isOn)
  }
}

private struct AddSomeoneTile: View {
  let action: () -> Void
  @Environment(\.palette) private var palette

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: "plus")
          .font(.system(size: 20, weight: .semibold))
          .foregroundStyle(palette.inkSoft)
          .frame(width: 40, height: 40)
          .overlay(
            Circle().strokeBorder(palette.line, style: StrokeStyle(lineWidth: 2, dash: [5, 4])))
        Text("Add someone")
          .font(.sans(19, .bold, .title3))
          .foregroundStyle(palette.inkSoft)
      }
      .frame(maxWidth: .infinity, minHeight: 60)
      .background(RoundedRectangle(cornerRadius: 28).fill(palette.surface))
      .contentShape(RoundedRectangle(cornerRadius: 28))
    }
    .buttonStyle(SquishButtonStyle(scale: 0.98))
    .accessibilityLabel("Add someone")
  }
}

import MWPKit
import SwiftUI

/// What the Cast tile opens while casting: the speaker the story is on, the other speakers to move
/// it to, and Stop casting. The SDK's own dialog can't move a story (picking another speaker there
/// does nothing while a session exists; see `CastController.startSession(deviceID:)`), so it is
/// only used to start casting.
struct CastSpeakersSheet: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @State private var list = CastSpeakerList()

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Text(app.cast.statusLine ?? "Not casting")
            .font(.serif(26, .title))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("cast.sheet.title")

          // Only a connected session whose story is on the speaker can be moved (not one that is
          // reconnecting, nor one left because someone else's media plays there: a move stops
          // that speaker).
          if app.cast.canMoveStory {
            Text("Move the story to")
              .font(.sans(15, .semibold, .subheadline))
              .foregroundStyle(palette.inkSoft)
              .padding(.top, 8)
            if list.speakers.isEmpty {
              Text("Looking for other speakers and TVs\u{2026}")
                .font(.sans(17))
                .foregroundStyle(palette.inkSoft)
            }
            ForEach(list.speakers) { speaker in
              Button {
                app.cast.send(.moveRequested(deviceID: speaker.id, name: speaker.name))
                dismiss()
              } label: {
                PillLabel(title: speaker.name, systemImage: "hifispeaker", kind: .secondary)
              }
              .buttonStyle(SquishButtonStyle())
              .accessibilityHint("Plays the story there instead")
            }
          }

          Button {
            app.cast.send(.stopRequested)
            dismiss()
          } label: {
            PillLabel(
              title: app.cast.isDetached ? "Disconnect" : "Stop casting",
              systemImage: "stop.fill", kind: .destructive)
          }
          .buttonStyle(SquishButtonStyle())
          .padding(.top, 12)
          .accessibilityHint(
            app.cast.isDetached
              ? "Leaves the speaker. If this phone was the only one connected, it may stop. "
                + "The story stays here, paused."
              : "Stops the speaker. The story stays here, paused."
          )
          .accessibilityIdentifier("cast.sheet.stop")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
      }
      .background(palette.bg.ignoresSafeArea())
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .onAppear { list.start() }
    .onDisappear { list.stop() }
    // The session ended meanwhile (e.g. from the speaker): nothing left to choose here.
    .onChange(of: app.cast.statusLine == nil) { _, ended in if ended { dismiss() } }
  }
}

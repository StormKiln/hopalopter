import MWPKit
import SwiftUI

/// First run on a device that is not paired and has no listeners: "Join your family". Scanning
/// the code or pasting the link goes to the Connect flow.
/// TODO(#134): typing a bare code needs a known API host; until the single-host fallback lands a
/// fresh device cannot type one, so this does not offer it. It can be put aside to look around,
/// and then does not come back (`FirstRunJoin`). No grown-up check: there is no family on the
/// device yet to protect, as for the "Connect this device" link under "Add the first listener".
struct JoinYourFamilyView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        VStack(alignment: .leading, spacing: 6) {
          Text(FirstRunJoin.title)
            .font(.serif(34, .largeTitle))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
          Text(FirstRunJoin.explanation)
            .font(.sans(17))
            .foregroundStyle(palette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("firstRun.explanation")
        }
        .padding(.top, 18)

        grownUpsCard

        Button {
          app.connectRequest = AppContainer.ConnectRequest()
        } label: {
          PillLabel(title: FirstRunJoin.joinButton, systemImage: "qrcode.viewfinder")
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityIdentifier("firstRun.join")

        Button {
          withAnimation(.easeInOut(duration: 0.35)) { app.dismissJoinYourFamily() }
        } label: {
          PillLabel(title: "Look around first", kind: .secondary)
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityIdentifier("firstRun.lookAround")

        Text(FirstRunJoin.honesty)
          .font(.sans(15))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("firstRun.honesty")
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 32)
      .frame(maxWidth: 560, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    .background(palette.bg.ignoresSafeArea())
  }

  /// Who has the code: the same card shape as the grown-up check, saying it is theirs to give.
  private var grownUpsCard: some View {
    HStack(spacing: 14) {
      Image(systemName: "lock.fill")
        .font(.system(size: 22, weight: .semibold))
        .foregroundStyle(palette.inkSoft)
        .frame(width: 40)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text("For grown-ups")
          .font(.sans(17, .bold, .headline))
          .foregroundStyle(palette.ink)
        Text(FirstRunJoin.grownUps)
          .font(.sans(14, .regular, .subheadline))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .padding(16)
    .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("firstRun.grownUps")
  }
}

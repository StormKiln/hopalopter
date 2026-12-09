import MWPKit
import SwiftUI

/// "Add a device": a one-time code from the server, as a QR code for the new device to scan
/// and in large letters to type, with a live countdown to when it runs out.
struct AddDeviceView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @State private var model: AddDeviceModel?

  static let qrSize: CGFloat = 240

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 22) {
          VStack(alignment: .leading, spacing: 6) {
            Text("Add a device")
              .font(.serif(30, .title))
              .foregroundStyle(palette.ink)
              .accessibilityAddTraits(.isHeader)
            Text("Scan this code on the new device. It works for 10 minutes.")
              .font(.sans(17))
              .foregroundStyle(palette.inkSoft)
              .fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity, alignment: .leading)

          if let model {
            content(model)
          }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 32)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
      }
      .background(palette.bg.ignoresSafeArea())
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .task { await start() }
  }

  private func start() async {
    guard model == nil else { return }
    let app = app
    // Not paired (disconnected meanwhile): the model shows why instead of a blank sheet.
    let model = AddDeviceModel(apiBase: app.pairedApiBase) {
      guard case .paired(let c) = app.credentials.load() else {
        throw SyncAPIError.unauthorized
      }
      return try await app.syncAPI.createPairingCode(c)
    }
    self.model = model
    await model.makeCode()
  }

  @ViewBuilder private func content(_ model: AddDeviceModel) -> some View {
    switch model.state {
    case .idle, .loading:
      ProgressView()
        .controlSize(.large)
        .frame(width: Self.qrSize + 40, height: Self.qrSize + 40)
        .accessibilityLabel("Making a code")
    case .failed(let message):
      Text(message)
        .font(.sans(17, .semibold))
        .foregroundStyle(palette.berry)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      newCodeButton(model, title: "Try again")
    case .ready(let code, let expiresAt, let link):
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let countdown = AddDeviceModel.countdown(until: expiresAt, now: context.date)
        VStack(spacing: 22) {
          qr(link: link, expired: countdown == nil)
          Text(code)
            .font(.sans(48, .bold, .largeTitle))
            .kerning(10)
            .monospacedDigit()
            .foregroundStyle(palette.ink)
            .accessibilityLabel("Code: \(code.map(String.init).joined(separator: " "))")
            .accessibilityIdentifier("addDevice.code")
          Text(countdown.map { "Works for \($0)" } ?? "This code has run out.")
            .font(.sans(17, .semibold))
            .monospacedDigit()
            .foregroundStyle(countdown == nil ? palette.berry : palette.inkSoft)
            .accessibilityLabel(
              AddDeviceModel.spokenCountdown(until: expiresAt, now: context.date))
          newCodeButton(model, title: "Make a new code")
        }
      }
    }
  }

  private func qr(link: URL, expired: Bool) -> some View {
    QRImage(text: link.absoluteString, size: Self.qrSize)
    .padding(20)
    // QR codes scan best dark on light, so the card stays white at night too.
    .background(RoundedRectangle(cornerRadius: 28).fill(Color.white))
    .overlay(
      RoundedRectangle(cornerRadius: 28).strokeBorder(palette.firefly.opacity(0.6), lineWidth: 3)
    )
    .opacity(expired ? 0.15 : 1)
    .accessibilityElement()
    .accessibilityLabel("QR code for the new device to scan")
    .accessibilityIdentifier("addDevice.qr")
  }

  private func newCodeButton(_ model: AddDeviceModel, title: String) -> some View {
    Button {
      Task { await model.makeCode() }
    } label: {
      PillLabel(title: title, systemImage: "arrow.clockwise", kind: .secondary)
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityIdentifier("addDevice.newCode")
  }
}

/// The QR image, made once per text (not on every countdown tick).
private struct QRImage: View {
  let text: String
  let size: CGFloat
  @Environment(\.displayScale) private var displayScale
  @State private var image: UIImage?

  var body: some View {
    Group {
      if let image {
        Image(uiImage: image)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
      } else {
        Color.clear
      }
    }
    .frame(width: size, height: size)
    .task(id: text) { image = QRCode.image(for: text, size: size, scale: displayScale) }
  }
}

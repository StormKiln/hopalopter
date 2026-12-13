import AVFoundation
import MWPKit
import SwiftUI
import UIKit

/// "Connect this device": scan the code from a connected phone, paste its link or type the
/// code, then confirm the family's host and this device's name. Nothing is joined until the
/// person taps Join (`PairingFlow`).
struct ConnectDeviceView: View {
  /// A link opened from outside the app (or DEBUG `-PairLink`), shown for confirmation.
  var initialURL: URL?

  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @State private var flow: PairingFlow?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          if let flow {
            switch flow.step {
            case .entry: EntryStep(flow: flow)
            case .confirm, .pairing: ConfirmStep(flow: flow)
            case .done: DoneStep { dismiss() }
            case .failed(_, let failure): FailedStep(flow: flow, failure: failure)
            }
          }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 32)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.25), value: flow?.step)
      }
      .scrollDismissesKeyboard(.interactively)
      .background(palette.bg.ignoresSafeArea())
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if !isBusy && flow?.step != .done {
            Button("Cancel") { dismiss() }
          }
        }
      }
    }
    .interactiveDismissDisabled(isBusy)
    .task { await start() }
  }

  private var isBusy: Bool {
    if case .pairing = flow?.step { return true }
    return false
  }

  private func start() async {
    guard flow == nil else { return }
    let app = app
    let flow = PairingFlow(
      policy: app.pairingPolicy, deviceName: UIDevice.current.name,
      sessionApiBase: { app.lastPairingApiBase },
      pairedApiBase: { app.pairedApiBase },
      isDisconnected: { app.sync.status == .disconnected },
      localListenerNames: { app.profiles.profiles.filter { !$0.deleted }.map(\.name) },
      holdsFamilyData: { app.holdsFamilyData },
      rememberApiBase: { app.lastPairingApiBase = $0 },
      pair: { link, name, replacing in
        try await app.pair(link, deviceName: name, replacingExisting: replacing)
      })
    // Open the link before showing anything, so the scanner (and its camera prompt) never
    // flashes up behind the confirmation.
    if let initialURL { flow.open(initialURL) }
    self.flow = flow
    #if DEBUG
      // The join task belongs to the flow, so it is not cancelled with this view's `.task`.
      if let initialURL, DebugLaunch.autoConfirmsPairing(initialURL) { flow.startJoin() }
    #endif
  }
}

// MARK: - Steps

private struct StepHeader: View {
  let title: String
  var subtitle: String?
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.serif(30, .title))
        .foregroundStyle(palette.ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      if let subtitle {
        Text(subtitle)
          .font(.sans(17))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// Scan, paste or type.
private struct EntryStep: View {
  let flow: PairingFlow
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.scenePhase) private var scenePhase
  @State private var code = ""
  @State private var cameraReady = QRScannerView.isAvailable
  @State private var cameraFailed = false
  @FocusState private var codeFocused: Bool

  var body: some View {
    StepHeader(
      title: "Connect this device",
      subtitle: app.sync.status == .disconnected
        ? "\(PairingFlow.reconnectText) Scan the code from a connected phone"
        : "Scan the code from a connected phone")

    scanner
      .frame(maxWidth: .infinity)
      .aspectRatio(1, contentMode: .fit)
      .frame(maxWidth: 360)
      .clipShape(RoundedRectangle(cornerRadius: 28))
      .frame(maxWidth: .infinity)

    Button {
      flow.paste(UIPasteboard.general.string ?? "")
    } label: {
      PillLabel(title: "Paste link", systemImage: "doc.on.clipboard", kind: .secondary)
    }
    .buttonStyle(SquishButtonStyle())
    .accessibilityIdentifier("connect.paste")

    VStack(alignment: .leading, spacing: 8) {
      // TODO(#134): a fresh device cannot type a bare code until the single-host fallback; until
      // then it is only offered once a link has said where the family is.
      if flow.canTypeCode {
        Text("Or type the code")
          .font(.sans(15, .semibold, .subheadline))
          .foregroundStyle(palette.inkSoft)
        HStack(spacing: 12) {
          TextField("Code", text: $code, prompt: Text("ABC234"))
            .font(.sans(24, .bold, .title2))
            .kerning(4)
            .foregroundStyle(palette.ink)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .keyboardType(.asciiCapable)
            .submitLabel(.go)
            .focused($codeFocused)
            .onSubmit(submitCode)
            .padding(.horizontal, 18)
            .frame(minHeight: 56)
            .background(RoundedRectangle(cornerRadius: 18).fill(palette.surface))
            .accessibilityIdentifier("connect.code")
          Button("Next", action: submitCode)
            .font(.sans(17, .bold))
            .foregroundStyle(palette.surface)
            .padding(.horizontal, 22)
            .frame(minHeight: 56)
            .background(Capsule().fill(palette.ink))
            .buttonStyle(SquishButtonStyle())
            .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      } else {
        Text(PairingFlow.needsHostText)
          .font(.sans(15))
          .foregroundStyle(palette.inkSoft)
          .fixedSize(horizontal: false, vertical: true)
      }
    }

    if let error = flow.entryError {
      Text(error)
        .font(.sans(15, .semibold))
        .foregroundStyle(palette.berry)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("connect.error")
    }
  }

  private func submitCode() {
    codeFocused = false
    flow.typeCode(code)
  }

  @ViewBuilder private var scanner: some View {
    if cameraReady && !cameraFailed {
      QRScannerView(
        onCode: { payload in
          guard let url = URL(string: payload) else { return }
          if flow.open(url) {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
          }
        },
        onFailure: { cameraFailed = true }
      )
      .accessibilityLabel("Camera. Point it at the code on the connected phone.")
    } else {
      VStack(spacing: 14) {
        Image(systemName: "qrcode.viewfinder")
          .font(.system(size: 54, weight: .regular))
          .foregroundStyle(palette.inkSoft)
          .accessibilityHidden(true)
        Text(cameraMessage)
          .font(.sans(16))
          .foregroundStyle(palette.inkSoft)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
        if cameraDenied {
          Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) {
              UIApplication.shared.open(url)
            }
          }
          .font(.sans(16, .semibold))
          .foregroundStyle(palette.ink)
          .frame(minHeight: 44)
        }
      }
      .padding(24)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(palette.surface)
      .task {
        await QRScannerView.requestAccessIfNeeded()
        cameraReady = QRScannerView.isAvailable
      }
      .onChange(of: scenePhase) { _, phase in
        guard phase == .active else { return }
        cameraReady = QRScannerView.isAvailable
        cameraFailed = false  // try again after the person comes back (e.g. from Settings)
      }
    }
  }

  private var cameraDenied: Bool {
    QRScannerView.isSupported && AVCaptureDevice.authorizationStatus(for: .video) == .denied
  }

  private var cameraMessage: String {
    if cameraFailed {
      return "The camera couldn't start. Paste the link or type the code instead."
    }
    if cameraDenied { return "Allow the camera in Settings to scan the code." }
    if QRScannerView.isSupported { return "Getting the camera ready…" }
    return "This device can't scan codes. Paste the link or type the code instead."
  }
}

/// "Join the family at <host>?" with the device name, then Join.
private struct ConfirmStep: View {
  @Bindable var flow: PairingFlow
  @Environment(\.palette) private var palette
  @State private var askingSwitch = false

  private var pairing: Bool {
    if case .pairing = flow.step { return true }
    return false
  }

  var body: some View {
    StepHeader(
      title: flow.confirmTitle,
      subtitle: "This device will share listeners, places and story counts with the family.")

    if let joining = flow.joiningListeners {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: "person.2.fill")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(palette.inkSoft)
          .accessibilityHidden(true)
        Text(joining)
          .font(.sans(16, .semibold))
          .foregroundStyle(palette.ink)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("connect.joiningListeners")
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 20).fill(palette.surface))
      .accessibilityElement(children: .combine)
    }

    if let warning = flow.replaceWarning {
      WarningCard(text: warning)
        .accessibilityIdentifier("connect.replaceWarning")
    }
    if let warning = flow.switchWarning {
      WarningCard(text: warning)
        .accessibilityIdentifier("connect.switchWarning")
    }

    VStack(alignment: .leading, spacing: 8) {
      Text("This device's name")
        .font(.sans(15, .semibold, .subheadline))
        .foregroundStyle(palette.inkSoft)
      TextField("This device's name", text: $flow.deviceName, prompt: Text("iPhone"))
        .font(.sans(20, .bold, .title3))
        .foregroundStyle(palette.ink)
        .textInputAutocapitalization(.words)
        .submitLabel(.done)
        .padding(.horizontal, 18)
        .frame(minHeight: 56)
        .background(RoundedRectangle(cornerRadius: 18).fill(palette.surface))
        .disabled(pairing)
        .accessibilityIdentifier("connect.name")
      Text("Other devices in the family see this name.")
        .font(.sans(13, .regular, .footnote))
        .foregroundStyle(palette.inkSoft)
    }

    Button {
      if flow.needsSwitchConfirmation {
        askingSwitch = true
      } else {
        flow.startJoin()
      }
    } label: {
      if pairing {
        HStack(spacing: 12) {
          ProgressView().tint(palette.surface)
          Text("Joining…")
        }
        .font(.sans(20, .bold, .title3))
        .foregroundStyle(palette.surface)
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(Capsule().fill(palette.ink))
      } else {
        PillLabel(title: "Join")
      }
    }
    .buttonStyle(SquishButtonStyle())
    .disabled(pairing)
    .accessibilityIdentifier("connect.join")
    // A grown-up's yes, in words, before anything is removed: the code may be for another family.
    .confirmationDialog("Join this family?", isPresented: $askingSwitch, titleVisibility: .visible) {
      Button("Join this family", role: .destructive) {
        flow.confirmSwitch()
        flow.startJoin()
      }
    } message: {
      Text(flow.switchConfirmationMessage)
    }

    if !pairing {
      Button {
        flow.cancel()
      } label: {
        PillLabel(title: "Use a different code", kind: .secondary)
      }
      .buttonStyle(SquishButtonStyle())
    }
  }
}

/// A caution on the confirmation (replacing a family, clearing one's data).
private struct WarningCard: View {
  let text: String
  @Environment(\.palette) private var palette

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(palette.berry)
        .accessibilityHidden(true)
      Text(text)
        .font(.sans(16, .semibold))
        .foregroundStyle(palette.ink)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 20).fill(palette.surface))
    .accessibilityElement(children: .combine)
  }
}

private struct DoneStep: View {
  let done: () -> Void
  @Environment(\.palette) private var palette

  var body: some View {
    VStack(spacing: 18) {
      ZStack {
        Circle().fill(palette.fireflyGlow).frame(width: 112, height: 112)
        Circle().fill(palette.firefly).frame(width: 88, height: 88)
        Image(systemName: "checkmark")
          .font(.system(size: 38, weight: .bold))
          .foregroundStyle(Color(hex: 0x1D1A10))
      }
      .accessibilityHidden(true)
      .padding(.top, 24)
      Text("Connected")
        .font(.serif(30, .title))
        .foregroundStyle(palette.ink)
        .accessibilityAddTraits(.isHeader)
      Text("Listeners, places and story counts now stay in step with your family.")
        .font(.sans(17))
        .foregroundStyle(palette.inkSoft)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      Button(action: done) { PillLabel(title: "Done") }
        .buttonStyle(SquishButtonStyle())
        .padding(.top, 8)
        .accessibilityIdentifier("connect.done")
    }
    .frame(maxWidth: .infinity)
  }
}

private struct FailedStep: View {
  let flow: PairingFlow
  let failure: PairingFailure
  @Environment(\.palette) private var palette

  var body: some View {
    StepHeader(title: "Couldn't connect")
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "exclamationmark.circle.fill")
        .font(.system(size: 20, weight: .semibold))
        .foregroundStyle(palette.berry)
        .accessibilityHidden(true)
      Text(failure.message)
        .font(.sans(17, .semibold))
        .foregroundStyle(palette.ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("connect.failure")
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 20).fill(palette.surface))
    .accessibilityElement(children: .combine)

    if failure == .invalidCode {
      Button {
        flow.cancel()
      } label: {
        PillLabel(title: "Use a new code")
      }
      .buttonStyle(SquishButtonStyle())
    } else {
      Button {
        flow.retry()
      } label: {
        PillLabel(title: "Try again")
      }
      .buttonStyle(SquishButtonStyle())
      Button {
        flow.cancel()
      } label: {
        PillLabel(title: "Use a different code", kind: .secondary)
      }
      .buttonStyle(SquishButtonStyle())
    }
  }
}

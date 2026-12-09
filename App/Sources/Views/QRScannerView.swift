import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit
import VisionKit

/// The camera scanning for a pairing QR code (VisionKit's data scanner). Reports each QR
/// payload it sees; the caller decides whether it is a pairing link.
struct QRScannerView: UIViewControllerRepresentable {
  let onCode: @MainActor (String) -> Void
  /// The camera couldn't start, or stopped being available.
  let onFailure: @MainActor () -> Void

  /// The device has a scanner-capable camera and the person allowed it.
  @MainActor static var isAvailable: Bool {
    DataScannerViewController.isSupported && DataScannerViewController.isAvailable
  }

  /// The device has a scanner-capable camera (whether or not access was granted yet).
  @MainActor static var isSupported: Bool { DataScannerViewController.isSupported }

  /// Asks for the camera once (the system remembers the answer).
  /// Never on a device that can't scan (the simulator, older iPads): there is nothing to ask for.
  static func requestAccessIfNeeded() async {
    guard await isSupported else { return }
    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
      _ = await AVCaptureDevice.requestAccess(for: .video)
    }
  }

  /// Reports when the scanner's view lands in a window: `startScanning()` throws before that.
  @MainActor final class WindowObserver: UIView {
    var onWindow: (() -> Void)?
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil { onWindow?() }
    }
  }

  func makeUIViewController(context: Context) -> DataScannerViewController {
    let scanner = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
      recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
      isHighlightingEnabled: true)
    scanner.delegate = context.coordinator
    let observer = WindowObserver()
    observer.isHidden = true
    observer.onWindow = { [weak scanner, coordinator = context.coordinator] in
      if let scanner { coordinator.startIfNeeded(scanner) }
    }
    scanner.view.addSubview(observer)
    return scanner
  }

  func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
    context.coordinator.onCode = onCode
    context.coordinator.onFailure = onFailure
    if scanner.view.window != nil { context.coordinator.startIfNeeded(scanner) }
  }

  static func dismantleUIViewController(
    _ scanner: DataScannerViewController, coordinator: Coordinator
  ) {
    scanner.stopScanning()
  }

  func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onFailure: onFailure) }

  @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
    var onCode: @MainActor (String) -> Void
    var onFailure: @MainActor () -> Void
    init(onCode: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
      self.onCode = onCode
      self.onFailure = onFailure
    }

    private var started = false

    /// Starts scanning once, after the view is in a window.
    func startIfNeeded(_ scanner: DataScannerViewController) {
      guard !started else { return }
      started = true  // one attempt: a failure is reported once, not on every view update
      do {
        try scanner.startScanning()
      } catch {
        // Not during a view update: let SwiftUI finish first.
        Task { @MainActor in self.onFailure() }
      }
    }

    func dataScanner(
      _ dataScanner: DataScannerViewController,
      becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
    ) {
      onFailure()
    }

    func dataScanner(
      _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
      allItems: [RecognizedItem]
    ) {
      for item in addedItems {
        if case .barcode(let code) = item, let payload = code.payloadStringValue {
          onCode(payload)
          return
        }
      }
    }
  }
}

/// A crisp QR code image (CoreImage), scaled by whole pixels with no smoothing.
enum QRCode {
  static func image(for text: String, size: CGFloat, scale: CGFloat) -> UIImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let pixels = size * scale
    let factor = max(1, (pixels / output.extent.width).rounded(.down))
    let scaled = output.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cg, scale: scale, orientation: .up)
  }
}

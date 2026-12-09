import CoreImage
import MWPKit
import SwiftUI
import UIKit

/// Decoded cover images and their average colours, shared by every screen and the lock screen.
/// Covers repeat across rows, so each URL is fetched and decoded once (memory-only cache).
@MainActor final class ArtworkCache {
  static let shared = ArtworkCache()

  private let images = NSCache<NSURL, UIImage>()
  private let tints = NSCache<NSURL, TintBox>()
  private var loading: [URL: Task<UIImage?, Never>] = [:]
  private final class TintBox {
    let rgb: RGB
    init(_ rgb: RGB) { self.rgb = rgb }
  }

  init() {
    images.countLimit = 120
    tints.countLimit = 120
  }

  func cachedImage(for url: URL) -> UIImage? { images.object(forKey: url as NSURL) }

  /// Fetches (file or https) and decodes off the main actor; concurrent callers share one load.
  func image(for url: URL) async -> UIImage? {
    if let hit = images.object(forKey: url as NSURL) { return hit }
    if let running = loading[url] { return await running.value }
    let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
      guard let (data, _) = try? await URLSession.shared.data(from: url),
        let image = UIImage(data: data)
      else { return nil }
      return await image.byPreparingForDisplay() ?? image
    }
    loading[url] = task
    let image = await task.value
    loading[url] = nil
    if let image { images.setObject(image, forKey: url as NSURL) }
    return image
  }

  /// The cover's average colour (`CIAreaAverage`, computed off the main actor), cached per URL.
  func tint(for url: URL) async -> RGB? {
    if let hit = tints.object(forKey: url as NSURL) { return hit.rgb }
    guard let image = await image(for: url) else { return nil }
    let rgb = await Task.detached(priority: .userInitiated) { Self.averageColor(of: image) }.value
    if let rgb { tints.setObject(TintBox(rgb), forKey: url as NSURL) }
    return rgb
  }

  private nonisolated static let context = CIContext(options: [.workingColorSpace: NSNull()])

  nonisolated static func averageColor(of image: UIImage) -> RGB? {
    guard let cg = image.cgImage else { return nil }
    let input = CIImage(cgImage: cg)
    guard
      let filter = CIFilter(
        name: "CIAreaAverage",
        parameters: [kCIInputImageKey: input, kCIInputExtentKey: CIVector(cgRect: input.extent)]),
      let output = filter.outputImage
    else { return nil }
    var pixel = [UInt8](repeating: 0, count: 4)
    context.render(
      output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
      format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    return RGB(r: Double(pixel[0]) / 255, g: Double(pixel[1]) / 255, b: Double(pixel[2]) / 255)
  }
}

extension RGB {
  init(_ color: Color) {
    let c = color.resolve(in: EnvironmentValues())
    self.init(r: Double(c.red), g: Double(c.green), b: Double(c.blue))
  }

  var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
}

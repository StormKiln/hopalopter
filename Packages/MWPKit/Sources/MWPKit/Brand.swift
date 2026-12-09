import Foundation
import SwiftUI

/// Branding constants. The display name comes from the app's Info.plist
/// (`CFBundleDisplayName`, set via `App/Config/Brand.xcconfig`); fonts are fixed here.
public enum Brand {
  /// Fallback used when there is no app bundle (e.g. `swift test` on macOS).
  static let fallbackDisplayName = "Magic Woods"

  public static var displayName: String {
    let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
    guard let value, !value.isEmpty else { return fallbackDisplayName }
    return value
  }

  // PostScript names, verified with `fc-scan` against the bundled TTFs.
  public static let titleFont = "YoungSerif-Regular"
  public static let bodyFont = "AtkinsonHyperlegibleNext-Regular"
  public static let bodySemiBoldFont = "AtkinsonHyperlegibleNext-SemiBold"
  public static let bodyBoldFont = "AtkinsonHyperlegibleNext-Bold"

  /// The bundled body face closest to `weight` (only Regular, SemiBold and Bold ship).
  public static func bodyFontName(for weight: Font.Weight) -> String {
    switch weight {
    case .medium, .semibold: bodySemiBoldFont
    case .bold, .heavy, .black: bodyBoldFont
    default: bodyFont
    }
  }
}

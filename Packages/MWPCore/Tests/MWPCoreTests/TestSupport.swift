import Foundation
import MWPCore

func fixture(_ name: String, ext: String = "json") -> Data {
  guard let url = Bundle.module.url(forResource: name, withExtension: ext) else {
    fatalError("Missing fixture \(name).\(ext)")
  }
  return try! Data(contentsOf: url)
}

func json(_ s: String) -> Data {
  Data(s.utf8)
}

func t(_ seconds: Double) -> Date {
  Date(timeIntervalSince1970: seconds)
}

/// The profiles as a failing `#expect` should show them: Swift Testing prints only the
/// expression, not the values, and a CI log is all there is of a failure that does not repeat
/// (the stamp is shown in the milliseconds `Merge` compares).
func shown(_ ps: [Profile]) -> String {
  ps.map {
    "\($0.id) kind=\($0.kind.rawValue) ms=\(epochMillis($0.updatedAt)) dev=\($0.deviceId) "
      + "name=\($0.name) deleted=\($0.deleted)"
  }.joined(separator: " | ")
}

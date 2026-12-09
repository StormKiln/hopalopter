import Foundation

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

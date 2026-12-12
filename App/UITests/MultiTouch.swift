import XCTest

/// Real multi-finger touches for UI tests, which XCUITest's public API cannot make (`twoFingerTap`
/// and `pinch` are quick gestures; there is no multi-finger hold). It drives the same private
/// classes XCUITest's own gestures are built on (`XCPointerEventPath`, `XCSynthesizedEventRecord`),
/// looked up by name at run time, so it only exists in the UI test target and nothing private is
/// linked into the app. If a future Xcode renames them, `touch` throws and the tests that need it
/// fail loudly ("MultiTouch unavailable"); the manual check in `docs/testing/kid-mode.md` remains
/// the fallback for real hands.
///
/// Fingers all land together here, on purpose. The synthesizer cannot land one finger later than
/// another: a path whose first event is after the record's start also puts a stray touch down at
/// the very start and lifts it a few milliseconds later (seen in the app: touches began at t=0 for
/// both fingers, the second ended 5 ms on, then began again at the real offset), so a recognizer
/// would see a lift that no person makes. Fingers landing one after the other, and a third
/// landing during the hold, are therefore a manual device check.
@MainActor
enum MultiTouch {
  /// One finger: where it lands, when (seconds from the start; 0, see above) and when it lifts.
  struct Finger {
    var point: CGPoint
    var down: TimeInterval
    var up: TimeInterval
  }

  struct Unavailable: Error, CustomStringConvertible {
    let what: String
    var description: String { "MultiTouch unavailable: \(what)" }
  }

  private typealias InitPath = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
  private typealias AtOffset = @convention(c) (AnyObject, Selector, Double) -> Void
  private typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
  private typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
  private typealias Synthesize =
    @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool

  /// Puts all the fingers down and up as scheduled and returns when the last has lifted.
  static func touch(_ fingers: [Finger]) throws {
    guard let pathClass = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
      let recordClass = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type
    else { throw Unavailable(what: "XCPointerEventPath or XCSynthesizedEventRecord is missing") }

    func imp<T>(_ object: AnyObject, _ name: String, as type: T.Type) throws -> (T, Selector) {
      let sel = NSSelectorFromString(name)
      guard let object = object as? NSObject, object.responds(to: sel) else {
        throw Unavailable(what: "\(name) is missing")
      }
      return (unsafeBitCast(object.method(for: sel), to: T.self), sel)
    }
    func allocated(_ cls: NSObject.Type) throws -> AnyObject {
      guard let object = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else {
        throw Unavailable(what: "alloc failed")
      }
      return object
    }

    let (initRecord, initRecordSel) = try imp(
      try allocated(recordClass), "initWithName:interfaceOrientation:", as: InitRecord.self)
    let record = initRecord(try allocated(recordClass), initRecordSel, "multi-touch", 1)
    for finger in fingers {
      let (initPath, initPathSel) = try imp(
        try allocated(pathClass), "initForTouchAtPoint:offset:", as: InitPath.self)
      let path = initPath(
        try allocated(pathClass), initPathSel, finger.point, finger.down)
      let (lift, liftSel) = try imp(path, "liftUpAtOffset:", as: AtOffset.self)
      lift(path, liftSel, finger.up)
      let (add, addSel) = try imp(record, "addPointerEventPath:", as: Add.self)
      add(record, addSel, path)
    }
    let (synthesize, synthesizeSel) = try imp(
      record, "synthesizeWithError:", as: Synthesize.self)
    var error: NSError?
    guard synthesize(record, synthesizeSel, &error) else {
      throw Unavailable(what: "synthesizing failed: \(error?.localizedDescription ?? "no error")")
    }
  }

  /// `count` fingers spread across the middle of `frame`, all landing together and lifting `hold`
  /// seconds later (a finger lifts at another time with `liftAt`: its index to seconds).
  static func hold(
    in frame: CGRect, fingers count: Int, for hold: TimeInterval,
    liftAt: [Int: TimeInterval] = [:]
  ) throws {
    let spacing: CGFloat = 36
    try touch(
      (0..<count).map { i in
        let x = frame.midX + (CGFloat(i) - CGFloat(count - 1) / 2) * spacing
        return Finger(point: CGPoint(x: x, y: frame.midY), down: 0, up: liftAt[i] ?? hold)
      })
  }
}

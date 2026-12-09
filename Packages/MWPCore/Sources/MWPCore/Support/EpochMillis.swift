import Foundation

/// Milliseconds since the Unix epoch, floored. The 1 microsecond nudge absorbs
/// Double representation error (a date parsed from "...00.002Z" can be 0.0019999...),
/// so wire decode -> encode is stable and Merge and the wire agree on the same ms.
public func epochMillis(_ d: Date) -> Int64 {
  Int64((d.timeIntervalSince1970 * 1000 + 0.001).rounded(.down))
}

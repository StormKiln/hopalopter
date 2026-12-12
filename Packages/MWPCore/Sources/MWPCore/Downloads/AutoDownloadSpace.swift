import Foundation

/// How much room automatic downloads must leave: nothing starts if less than 1 GB or 10% of the
/// disk would be free once the plan is downloaded (whichever is more). Pure: the caller reads the
/// disk.
public enum AutoDownloadSpace {
  /// Decimal gigabyte, the unit the system's storage screen shows.
  public static let minimumFreeBytes: Int64 = 1_000_000_000
  public static let minimumFreeFraction = 0.10

  /// - Parameters:
  ///   - needed: bytes still to fetch (stories already on the device or running are not counted).
  ///   - available: bytes free now.
  ///   - total: the disk's size; 0 when unknown, which leaves only the floor.
  public static func hasRoom(needing needed: Int64, available: Int64, total: Int64) -> Bool {
    let reserve = max(minimumFreeBytes, Int64(Double(max(total, 0)) * minimumFreeFraction))
    let (left, overflow) = available.subtractingReportingOverflow(max(needed, 0))
    return !overflow && left >= reserve
  }
}

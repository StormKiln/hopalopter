import Testing

@testable import MWPCore

/// "Nothing starts if less than 1 GB or 10% would be left after the plan."
@Suite struct AutoDownloadSpaceTests {
  private let gb: Int64 = 1_000_000_000

  @Test func aSmallDiskKeepsAGigabyte() {
    // 8 GB disk: 10% is 0.8 GB, so the 1 GB floor applies.
    #expect(AutoDownloadSpace.hasRoom(needing: 100, available: 2 * gb + 100, total: 8 * gb))
    #expect(!AutoDownloadSpace.hasRoom(needing: 100, available: gb + 99, total: 8 * gb))
    #expect(AutoDownloadSpace.hasRoom(needing: 100, available: gb + 100, total: 8 * gb))
  }

  @Test func aBigDiskKeepsTenPercent() {
    // 256 GB disk: 10% is 25.6 GB, more than the floor.
    let total = 256 * gb
    #expect(!AutoDownloadSpace.hasRoom(needing: gb, available: 26 * gb, total: total))
    #expect(AutoDownloadSpace.hasRoom(needing: gb, available: 27 * gb, total: total))
  }

  @Test func nothingToFetchOnlyNeedsTheReserveToBeThere() {
    #expect(AutoDownloadSpace.hasRoom(needing: 0, available: gb, total: 8 * gb))
    #expect(!AutoDownloadSpace.hasRoom(needing: 0, available: gb - 1, total: 8 * gb))
  }

  @Test func anUnknownTotalStillKeepsTheFloor() {
    #expect(!AutoDownloadSpace.hasRoom(needing: 0, available: gb - 1, total: 0))
    #expect(AutoDownloadSpace.hasRoom(needing: 0, available: gb, total: 0))
  }

  @Test func needingMoreThanIsAvailableNeverHasRoom() {
    #expect(!AutoDownloadSpace.hasRoom(needing: 5 * gb, available: gb, total: 8 * gb))
    #expect(!AutoDownloadSpace.hasRoom(needing: Int64.max, available: gb, total: 8 * gb))
  }
}

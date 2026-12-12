import Foundation
import SwiftData

/// Builds the one `ModelContainer` (profiles, progress, state, favourites, listens, outbox)
/// shared by `SwiftDataFamilyStore` and `SwiftDataOutbox`.
public enum SwiftDataStack {
  /// New entities, and new properties that have a default, only ever add: an existing store then
  /// opens with SwiftData's automatic lightweight migration (`SwiftDataMigrationTests` keeps that
  /// honest). Changing or removing a stored property needs a versioned schema and a migration
  /// plan.
  static let schema = Schema([
    ProfileRecord.self, ProgressRecord.self, StateRecord.self, FavouriteRecord.self,
    ListenRecord.self, OutboxRecord.self, OutboxCounterRecord.self,
  ])

  /// The app entry point: one container (`url` nil means in-memory) shared by a store and an
  /// outbox, so family writes and their queued ops live in the same database.
  public static func make(url: URL?) throws -> (
    store: SwiftDataFamilyStore, outbox: SwiftDataOutbox
  ) {
    let container =
      if let url { try makeContainer(url: url) } else { try makeContainer(inMemory: true) }
    return (
      SwiftDataFamilyStore(modelContainer: container), SwiftDataOutbox(modelContainer: container)
    )
  }

  /// Per-type `make(inMemory:)` factories build a separate container each: for tests only.
  public static func makeContainer(inMemory: Bool) throws -> ModelContainer {
    try ModelContainer(
      for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: inMemory))
  }

  /// On-disk container at `url` (used by the app and by relaunch tests).
  public static func makeContainer(url: URL) throws -> ModelContainer {
    try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
  }
}

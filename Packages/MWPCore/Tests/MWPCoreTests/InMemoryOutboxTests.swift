import Foundation
import MWPCore
import Testing

@Suite struct InMemoryOutboxTests {
  private func op(_ n: Int) -> SyncOp {
    .state(
      ProfileState(profileId: "p\(n)", lastEpisodeId: "e", updatedAt: t(Double(n)), deviceId: "a"))
  }

  @Test func preservesOrderAndAcks() async throws {
    let box = InMemoryOutbox()
    for n in 1...3 { try await box.append(op(n)) }
    #expect(try await box.pending(limit: 10).map(\.seq) == [1, 2, 3])
    #expect(try await box.pending(limit: 2).map(\.seq) == [1, 2])
    #expect(try await box.pending(limit: 0).isEmpty)
    try await box.acknowledge(through: 2)
    #expect(try await box.pending(limit: 10).map(\.op) == [op(3)])
  }

  @Test func seqIsNeverReset() async throws {
    let box = InMemoryOutbox()
    try await box.append(op(1))
    try await box.acknowledge(through: 1)
    try await box.append(op(1))
    #expect(try await box.pending(limit: 10).map(\.seq) == [2])
  }
}

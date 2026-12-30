import ComposableDiagnostics
import Foundation
import Testing

struct DiagnosticSimulatorMailboxTests {
  @Test func explicitMarkerRoundTripAndReceipt() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mailbox = DiagnosticSimulatorMailbox(directory: dir)
    #expect(try mailbox.readMarker() == nil)
    #expect(!FileManager.default.fileExists(atPath: dir.path))

    let marker = try mailbox.start(storeID: "counter", bundleID: "test.demo")
    #expect(try mailbox.readMarker() == marker)
    let payload = try DiagnosticPayload.encode(42)
    let request = DiagnosticSimulatorCommand(marker: marker, kind: .restore, snapshot: payload)
    try mailbox.send(command: request)
    #expect(throws: DiagnosticSimulatorMailboxError.busy) {
      try mailbox.send(command: request)
    }
    let received = try #require(try mailbox.nextCommand(marker: marker))
    #expect(received == request)
    #expect(try received.snapshot?.decode(Int.self) == 42)
    #expect(try mailbox.nextCommand(marker: marker) == nil)
    try mailbox.complete(command: received, status: .applied)
    let receipt = try #require(try mailbox.readReceipt())
    #expect(receipt.commandID == request.id)
    #expect(receipt.nonce == marker.nonce)
    #expect(receipt.status == .applied)
    try mailbox.stop(marker: marker)
    #expect(try mailbox.readMarker() == nil)
  }

  @Test func staleNonceAndMissingRestorePayloadRejected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mailbox = DiagnosticSimulatorMailbox(directory: dir)
    let old = try mailbox.start(storeID: "counter", bundleID: "test.demo")
    let current = try mailbox.start(storeID: "counter", bundleID: "test.demo")
    #expect(old.nonce != current.nonce)
    #expect(throws: DiagnosticSimulatorMailboxError.invalidCommand) {
      try mailbox.send(command: .init(marker: old, kind: .pause))
    }
    #expect(throws: DiagnosticSimulatorMailboxError.invalidCommand) {
      try mailbox.send(command: .init(marker: current, kind: .restore))
    }
    #expect(throws: DiagnosticSimulatorMailboxError.invalidCommand) {
      try mailbox.send(
        command: .init(marker: current, kind: .resume, snapshot: try DiagnosticPayload.encode(1))
      )
    }
    #expect(throws: DiagnosticSimulatorMailboxError.invalidCommand) {
      try mailbox.send(
        command: .init(
          marker: current,
          kind: .restore,
          snapshot: try DiagnosticPayload.encodeProjection(1)
        )
      )
    }
    #expect(try mailbox.nextCommand(marker: current) == nil)
    try mailbox.stop(marker: old)
    #expect(try mailbox.readMarker() == current)
  }

  @Test func oversizedSnapshotAndSymlinkMarkerRejected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mailbox = DiagnosticSimulatorMailbox(directory: dir)
    let marker = try mailbox.start(storeID: "counter", bundleID: "test.demo")
    let payload = try DiagnosticPayload.encode(String(repeating: "x", count: 140 * 1024))
    #expect(throws: DiagnosticSimulatorMailboxError.oversized) {
      try mailbox.send(command: .init(marker: marker, kind: .restore, snapshot: payload))
    }
    let markerURL = dir.appendingPathComponent("marker.json")
    let outside = dir.appendingPathComponent("outside.json")
    try FileManager.default.moveItem(at: markerURL, to: outside)
    try FileManager.default.createSymbolicLink(at: markerURL, withDestinationURL: outside)
    #expect(throws: DiagnosticSimulatorMailboxError.symbolicLink) {
      _ = try mailbox.readMarker()
    }
  }
}

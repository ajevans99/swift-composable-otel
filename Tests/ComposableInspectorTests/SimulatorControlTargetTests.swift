import ComposableDiagnostics
import Foundation
import Testing

@testable import ComposableInspector

private func makeTestContainer() throws -> URL {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "InspectorControlTest-\(UUID().uuidString)",
    isDirectory: true
  )
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  return root
}

@Test
func connectionNeverCreatesMarkerAndVerifiesBundleStoreAndReceipt() throws {
  let root = try makeTestContainer()
  defer { try? FileManager.default.removeItem(at: root) }
  let mailbox = try SimulatorControlTarget.mailbox(in: root)
  let bundle = try #require(SimulatorBundleIdentifier("com.example.demo"))
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.verify(mailbox: mailbox, bundle: bundle, storeID: "demo")
  }
  #expect(!FileManager.default.fileExists(atPath: mailbox.directory.path))

  // Simulate the explicitly enabled app, not the inspector, creating a marker.
  let marker = try mailbox.start(storeID: "demo", bundleID: bundle.value)
  let matched = try SimulatorControlTarget.verify(mailbox: mailbox, bundle: bundle, storeID: "demo")
  #expect(matched == marker)
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.verify(mailbox: mailbox, bundle: bundle, storeID: "other")
  }
  let otherBundle = try #require(SimulatorBundleIdentifier("com.example.other"))
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.verify(mailbox: mailbox, bundle: otherBundle, storeID: "demo")
  }

  let payload = try DiagnosticPayload.encode(["count": 3])
  let snapshot = CapturedState(
    event: DiagnosticEvent(
      sequence: 1,
      offsetNanoseconds: 0,
      kind: .checkpoint,
      storeID: "demo",
      name: "Start",
      payloads: ["state": payload]
    ),
    payload: payload
  )
  let restore = try SimulatorControlTarget.command(
    marker: marker,
    kind: .restore,
    capturedState: snapshot
  )
  #expect(restore.snapshot == payload)
  try mailbox.send(command: restore)
  let consumedValue = try mailbox.nextCommand(marker: marker)
  let consumed = try #require(consumedValue)
  #expect(consumed.id == restore.id)
  try mailbox.complete(command: consumed, status: .applied)
  let receiptValue = try mailbox.readReceipt()
  let receipt = try #require(receiptValue)
  #expect(SimulatorControlTarget.matches(receipt, command: restore))
  let next = try SimulatorControlTarget.command(marker: marker, kind: .pause, capturedState: nil)
  #expect(!SimulatorControlTarget.matches(receipt, command: next))
}

@Test
func restoreRejectsProjectionIncorrectStoreAndFabricatedState() throws {
  let root = try makeTestContainer()
  defer { try? FileManager.default.removeItem(at: root) }
  let mailbox = try SimulatorControlTarget.mailbox(in: root)
  let marker = try mailbox.start(storeID: "demo", bundleID: "com.example.demo")
  let projection = try DiagnosticPayload.encodeProjection(["count": 3])
  let secret = try DiagnosticPayload.encode(["count": 3])
  let event = DiagnosticEvent(
    sequence: 1,
    offsetNanoseconds: 0,
    kind: .checkpoint,
    storeID: "demo",
    name: "Projected",
    payloads: ["state": projection]
  )
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.command(
      marker: marker,
      kind: .restore,
      capturedState: .init(event: event, payload: projection)
    )
  }
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.command(
      marker: marker,
      kind: .restore,
      capturedState: .init(event: event, payload: secret)
    )
  }
  let wrongStore = DiagnosticEvent(
    sequence: 1,
    offsetNanoseconds: 0,
    kind: .checkpoint,
    storeID: "other",
    name: "Other",
    payloads: ["state": secret]
  )
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.command(
      marker: marker,
      kind: .restore,
      capturedState: .init(event: wrongStore, payload: secret)
    )
  }
}

@Test
func containerCannotRedirectMailboxWithASymlink() throws {
  let root = try makeTestContainer()
  let elsewhere = try makeTestContainer()
  defer {
    try? FileManager.default.removeItem(at: root)
    try? FileManager.default.removeItem(at: elsewhere)
  }
  try FileManager.default.createSymbolicLink(
    at: root.appendingPathComponent("Documents"),
    withDestinationURL: elsewhere
  )
  #expect(throws: SimulatorControlTargetError.self) {
    try SimulatorControlTarget.mailbox(in: root)
  }
}

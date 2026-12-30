import Foundation
import Testing

@testable import ComposableDiagnostics

struct DiagnosticRecorderTests {
  @Test func defaultPolicyKeepsMetadataAndDropsEveryPayload() throws {
    let recorder = DiagnosticRecorder()
    let raw = try DiagnosticPayload.encode("secret")
    let projected = try DiagnosticPayload.encodeProjection(3)
    let correlation = UUID()
    let parent = UUID()
    #expect(recorder.capturePolicy == .metadataOnly)
    #expect(
      recorder.record(
        kind: .action,
        storeID: "counter",
        name: "increment",
        correlationID: correlation,
        parentID: parent,
        payloads: ["action": raw, "count": projected]
      ) == 1
    )
    let session = recorder.snapshot()
    let event = try #require(session.events.first)
    #expect(event.payloads.isEmpty)
    #expect(event.omittedPayloadKeys == ["action", "count"])
    #expect(event.correlationID == correlation)
    #expect(event.parentID == parent)
    #expect(!session.hasGaps)
    #expect(session.hasPayloadOmissions)
    #expect(try DiagnosticArchive.decode(DiagnosticArchive.encode(session)) == session)
  }

  @Test func projectionPolicyDoesNotAcceptRawPayloads() throws {
    let recorder = DiagnosticRecorder(
      configuration: .init(capturePolicy: .projectedPayloads)
    )
    let raw = try DiagnosticPayload.encode("secret")
    let projected = try DiagnosticPayload.encodeProjection(7)
    recorder.record(
      kind: .stateTransition,
      storeID: "counter",
      name: "set-count",
      payloads: ["before": raw, "after": projected]
    )
    let event = try #require(recorder.snapshot().events.first)
    #expect(event.payloads == ["after": projected])
    #expect(event.omittedPayloadKeys == ["before"])
  }

  @Test func eventEvictionProducesAnExplicitCompressedGap() throws {
    let recorder = DiagnosticRecorder(configuration: .init(maxEventCount: 3))
    for index in 1...9 {
      #expect(
        recorder.record(kind: .note, storeID: "s", name: "event-\(index)") == UInt64(index)
      )
    }
    let session = recorder.snapshot()
    #expect(session.lastSequence == 9)
    #expect(session.events.map(\.sequence) == [1, 7, 8, 9])
    #expect(session.events.first?.kind == .gap)
    #expect(session.events.first?.gap == DiagnosticGap(firstSequence: 1, lastSequence: 6))
    #expect(session.hasGaps)
    #expect(!session.hasPayloadOmissions)
    try DiagnosticArchive.validate(session)
  }

  @Test func byteLimitAndOversizedRecordsPreserveLossSemantics() throws {
    let budget = 640
    let recorder = DiagnosticRecorder(
      configuration: .init(
        maxEventCount: 20,
        maxRetainedBytes: budget,
        maxPayloadBytes: 200,
        capturePolicy: .localSensitivePayloads
      )
    )
    let oversized = try DiagnosticPayload.encode(String(repeating: "x", count: 1_000))
    #expect(
      recorder.record(kind: .action, storeID: "s", name: "first", payloads: ["action": oversized])
        == 1
    )
    let first = try #require(recorder.snapshot().events.first)
    #expect(first.payloads.isEmpty)
    #expect(first.omittedPayloadKeys == ["action"])

    #expect(
      recorder.record(kind: .note, storeID: "s", name: String(repeating: "m", count: 2_000)) == nil
    )
    #expect(recorder.record(kind: .note, storeID: "s", name: "third") == 3)
    let middle = recorder.snapshot()
    #expect(
      middle.events.first(where: { $0.kind == .gap })?.gap
        == .init(firstSequence: 2, lastSequence: 2)
    )

    let payload = try DiagnosticPayload.encode(String(repeating: "y", count: 100))
    for _ in 0..<10 {
      recorder.record(kind: .action, storeID: "s", name: "next", payloads: ["action": payload])
    }
    #expect(
      recorder.record(kind: .note, storeID: "s", name: String(repeating: "z", count: 2_000)) == nil
    )
    let final = recorder.snapshot()
    let retained = final.events.filter { $0.kind != .gap }
    let encodedBytes = try retained.reduce(0) {
      $0 + (try DiagnosticJSON.encoder().encode($1).count)
    }
    #expect(encodedBytes <= budget)
    #expect(final.lastSequence == 14)
    #expect(final.events.last?.gap == .init(firstSequence: 14, lastSequence: 14))
    try DiagnosticArchive.validate(final)
  }

  @Test func eventPayloadBudgetCanFallBackToMetadata() throws {
    let recorder = DiagnosticRecorder(
      configuration: .init(
        maxRetainedBytes: 400,
        maxPayloadBytes: 300,
        capturePolicy: .localSensitivePayloads
      )
    )
    let a = try DiagnosticPayload.encode(String(repeating: "a", count: 180))
    let b = try DiagnosticPayload.encode(String(repeating: "b", count: 180))
    #expect(
      recorder.record(
        kind: .stateTransition,
        storeID: "s",
        name: "set",
        payloads: ["before": a, "after": b]
      ) == 1
    )
    let event = try #require(recorder.snapshot().events.first)
    #expect(event.payloads.isEmpty)
    #expect(event.omittedPayloadKeys == ["after", "before"])
    #expect(!recorder.snapshot().hasGaps)
  }

  @Test func disabledRetentionAndTooManyPayloadsAreVisibleGaps() throws {
    let disabled = DiagnosticRecorder(configuration: .init(maxEventCount: 0))
    for _ in 0..<10 {
      #expect(disabled.record(kind: .action, storeID: "s", name: "dropped") == nil)
    }
    let snapshot = disabled.snapshot()
    #expect(snapshot.events.count == 1)
    #expect(snapshot.events[0].gap == .init(firstSequence: 1, lastSequence: 10))
    #expect(snapshot.lastSequence == 10)
    try DiagnosticArchive.validate(snapshot)

    let limited = DiagnosticRecorder(configuration: .init(maxPayloadsPerEvent: 1))
    let payload = try DiagnosticPayload.encodeProjection(1)
    #expect(
      limited.record(
        kind: .action,
        storeID: "s",
        name: "many",
        payloads: ["a": payload, "b": payload]
      ) == nil
    )
    #expect(limited.snapshot().hasGaps)
  }

  @Test func concurrentRecordingAndSnapshotsHaveValidOrderedSequences() async throws {
    let recorder = DiagnosticRecorder(
      configuration: .init(maxEventCount: 1_000, maxRetainedBytes: 2 * 1024 * 1024)
    )
    let okay = await withTaskGroup(of: Bool.self) { group in
      for worker in 0..<8 {
        group.addTask {
          for index in 0..<50 {
            guard recorder.record(kind: .note, storeID: "s", name: "\(worker)-\(index)") != nil
            else { return false }
            if index.isMultiple(of: 10) {
              do { try DiagnosticArchive.validate(recorder.snapshot()) } catch { return false }
            }
          }
          return true
        }
      }
      var allCorrect = true
      for await correct in group { allCorrect = allCorrect && correct }
      return allCorrect
    }
    #expect(okay)
    let session = recorder.snapshot()
    #expect(session.events.count == 400)
    #expect(session.events.map(\.sequence) == Array(1...400).map(UInt64.init))
    let offsets = session.events.map(\.offsetNanoseconds)
    #expect(offsets == offsets.sorted())
    #expect(!session.hasGaps)
    try DiagnosticArchive.validate(session)
  }
}

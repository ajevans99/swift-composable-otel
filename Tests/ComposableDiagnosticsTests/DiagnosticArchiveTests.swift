import Foundation
import Testing

@testable import ComposableDiagnostics

struct DiagnosticArchiveTests {
  private func event(
    _ sequence: UInt64 = 1,
    offset: UInt64 = 0,
    payloads: [String: DiagnosticPayload] = [:]
  ) -> DiagnosticEvent {
    DiagnosticEvent(
      sequence: sequence,
      offsetNanoseconds: offset,
      kind: .action,
      storeID: "counter",
      name: "increment",
      payloads: payloads
    )
  }

  @Test func archiveRedactsSensitivePayloadsUnlessExplicitlyRequested() throws {
    let sensitive = try DiagnosticPayload.encode("local secret")
    let projected = try DiagnosticPayload.encodeProjection(8)
    let session = DiagnosticSession(
      events: [event(payloads: ["action": sensitive, "count": projected])],
      capturePolicy: .localSensitivePayloads
    )

    let safeArchive = try DiagnosticArchive.encode(session)
    #expect(try safeArchive == DiagnosticArchive.encode(session))
    let safe = try DiagnosticArchive.decode(safeArchive)
    #expect(safe.sessionID == session.sessionID)
    #expect(safe.events[0].payloads == ["count": projected])
    #expect(safe.events[0].omittedPayloadKeys == ["action"])
    #expect(safe.hasPayloadOmissions)
    #expect(!safe.hasGaps)
    #expect(
      !String(decoding: safeArchive, as: UTF8.self).contains(sensitive.data.base64EncodedString())
    )

    let localArchive = try DiagnosticArchive.encode(session, includingSensitivePayloads: true)
    #expect(try DiagnosticArchive.decode(localArchive) == session)
  }

  @Test func rejectsUnknownVersionsAndOversizedInputBeforeDecodingEvents() throws {
    let unknown = Data(#"{"formatVersion":99}"#.utf8)
    #expect(throws: DiagnosticArchiveError.unsupportedFormatVersion(99)) {
      try DiagnosticArchive.decode(unknown)
    }
    #expect(throws: DiagnosticArchiveError.archiveTooLarge) {
      try DiagnosticArchive.decode(unknown, limits: .init(maxBytes: 4))
    }

    let session = DiagnosticSession(events: [event()])
    #expect(throws: DiagnosticArchiveError.tooManyEvents) {
      try DiagnosticArchive.encode(session, limits: .init(maxEvents: 0))
    }
    #expect(throws: DiagnosticArchiveError.archiveTooLarge) {
      try DiagnosticArchive.encode(session, limits: .init(maxBytes: 16))
    }
  }

  @Test func rejectsImplicitGapsBackwardOffsetsAndInconsistentHighWaterMark() throws {
    let missing = DiagnosticSession(events: [event(1), event(3)])
    #expect(missing.hasGaps)
    #expect(throws: DiagnosticArchiveError.invalidTimeline(sequence: 3)) {
      try DiagnosticArchive.validate(missing)
    }
    #expect(throws: DiagnosticArchiveError.invalidTimeline(sequence: 2)) {
      try DiagnosticArchive.validate(
        DiagnosticSession(events: [event(1, offset: 5), event(2, offset: 4)])
      )
    }
    #expect(throws: DiagnosticArchiveError.inconsistentSession) {
      try DiagnosticArchive.validate(DiagnosticSession(events: [event(1)], lastSequence: 2))
    }
    #expect(throws: DiagnosticArchiveError.inconsistentSession) {
      try DiagnosticArchive.validate(
        DiagnosticSession(events: [event(1)], sequenceOverflowed: true)
      )
    }
  }

  @Test func acceptsCompressedExplicitGapsWithoutExpandingTheirRange() throws {
    let gap = DiagnosticEvent(
      sequence: 1,
      offsetNanoseconds: 0,
      kind: .gap,
      storeID: "",
      name: "lost",
      gap: DiagnosticGap(firstSequence: 1, lastSequence: UInt64.max)
    )
    let session = DiagnosticSession(
      events: [gap],
      lastSequence: UInt64.max,
      sequenceOverflowed: true
    )
    #expect(session.hasGaps)
    #expect(try DiagnosticArchive.decode(DiagnosticArchive.encode(session)) == session)
  }

  @Test func rejectsMalformedGapAndOversizeOrMalformedPayloads() throws {
    let gap = DiagnosticEvent(
      sequence: 1,
      offsetNanoseconds: 0,
      kind: .gap,
      storeID: "",
      name: "lost",
      gap: .init(firstSequence: 2, lastSequence: 3)
    )
    #expect(throws: DiagnosticArchiveError.invalidTimeline(sequence: 1)) {
      try DiagnosticArchive.validate(DiagnosticSession(events: [gap]))
    }

    let invalid = DiagnosticPayload(data: Data("not JSON".utf8), typeName: "String")
    let malformed = DiagnosticSession(events: [event(payloads: ["action": invalid])])
    #expect(throws: DiagnosticArchiveError.invalidPayload(sequence: 1)) {
      try DiagnosticArchive.validate(malformed)
    }

    let payload = try DiagnosticPayload.encodeProjection("longer")
    let valid = DiagnosticSession(events: [event(payloads: ["one": payload, "two": payload])])
    #expect(throws: DiagnosticArchiveError.tooManyPayloads(sequence: 1)) {
      try DiagnosticArchive.validate(valid, limits: .init(maxPayloadsPerEvent: 1))
    }
    #expect(throws: DiagnosticArchiveError.payloadTooLarge(sequence: 1)) {
      try DiagnosticArchive.validate(valid, limits: .init(maxPayloadBytes: 2))
    }
  }
}

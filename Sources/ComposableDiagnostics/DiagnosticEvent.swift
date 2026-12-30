import Foundation

public enum DiagnosticEventKind: String, Codable, Sendable, Equatable, CaseIterable {
  case checkpoint
  case action
  case stateTransition
  case effectStarted
  case effectOutput
  case effectCompleted
  case effectCancelled
  case effectFailed
  case dependencyStarted
  case dependencyResult
  case dependencyFailed
  case dependencyCancelled
  case gap
  case note
}

/// A compressed range of event sequences that cannot be replayed. The lost
/// events' contents, exact timestamps and store identity are not reconstructed.
public struct DiagnosticGap: Codable, Sendable, Equatable {
  public let firstSequence: UInt64
  public let lastSequence: UInt64

  public init(firstSequence: UInt64, lastSequence: UInt64) {
    self.firstSequence = firstSequence
    self.lastSequence = lastSequence
  }
}

/// An immutable journal entry. Sequences begin at one and are ordered within a
/// session, across stores and threads. Offsets are from that session's monotonic
/// clock, not wall-clock timestamps.
public struct DiagnosticEvent: Codable, Sendable, Equatable, Identifiable {
  public typealias Kind = DiagnosticEventKind

  public let sequence: UInt64
  public let offsetNanoseconds: UInt64
  public let kind: DiagnosticEventKind
  public let storeID: String
  public let name: String
  public let correlationID: UUID?
  public let parentID: UUID?
  public let payloads: [String: DiagnosticPayload]
  /// Keys supplied by the producer but not retained, for example due to
  /// policy, size limits or explicit export redaction.
  public let omittedPayloadKeys: [String]
  /// Present only for gap events. A gap's sequence is the range's first sequence.
  public let gap: DiagnosticGap?

  public var id: UInt64 { sequence }
  public var offsetNanos: UInt64 { offsetNanoseconds }

  public init(
    sequence: UInt64,
    offsetNanoseconds: UInt64,
    kind: DiagnosticEventKind,
    storeID: String,
    name: String,
    correlationID: UUID? = nil,
    parentID: UUID? = nil,
    payloads: [String: DiagnosticPayload] = [:],
    omittedPayloadKeys: [String] = [],
    gap: DiagnosticGap? = nil
  ) {
    self.sequence = sequence
    self.offsetNanoseconds = offsetNanoseconds
    self.kind = kind
    self.storeID = storeID
    self.name = name
    self.correlationID = correlationID
    self.parentID = parentID
    self.payloads = payloads
    self.omittedPayloadKeys = Array(Set(omittedPayloadKeys)).sorted()
    self.gap =
      gap
      ?? (kind == .gap
        ? DiagnosticGap(firstSequence: sequence, lastSequence: sequence) : nil)
  }

  func retainingPayloads(where shouldRetain: (DiagnosticPayload) -> Bool) -> Self {
    var retained: [String: DiagnosticPayload] = [:]
    var omitted = omittedPayloadKeys
    for (key, payload) in payloads {
      if shouldRetain(payload) {
        retained[key] = payload
      } else {
        omitted.append(key)
      }
    }
    return Self(
      sequence: sequence,
      offsetNanoseconds: offsetNanoseconds,
      kind: kind,
      storeID: storeID,
      name: name,
      correlationID: correlationID,
      parentID: parentID,
      payloads: retained,
      omittedPayloadKeys: omitted,
      gap: gap
    )
  }

  static func lost(
    from firstSequence: UInt64,
    through lastSequence: UInt64,
    offsetNanoseconds: UInt64
  ) -> Self {
    Self(
      sequence: firstSequence,
      offsetNanoseconds: offsetNanoseconds,
      kind: .gap,
      storeID: "",
      name: "Events not retained",
      gap: .init(firstSequence: firstSequence, lastSequence: lastSequence)
    )
  }
}

/// A self-contained snapshot of the local diagnostic journal. A complete
/// sequence is not necessarily replayable: stores may need typed checkpoints,
/// actions, state transitions and dependency transcripts not present here.
public struct DiagnosticSession: Codable, Sendable, Equatable {
  public static let currentFormatVersion = 1

  public let formatVersion: Int
  public let sessionID: UUID
  public let events: [DiagnosticEvent]
  public let capturePolicy: DiagnosticCapturePolicy
  /// High-water mark, including attempts that could not be retained.
  public let lastSequence: UInt64
  /// Extremely long-lived recorders stop issuing IDs instead of wrapping.
  public let sequenceOverflowed: Bool

  public init(
    formatVersion: Int = Self.currentFormatVersion,
    sessionID: UUID = UUID(),
    events: [DiagnosticEvent],
    capturePolicy: DiagnosticCapturePolicy = .metadataOnly,
    lastSequence: UInt64? = nil,
    sequenceOverflowed: Bool = false
  ) {
    self.formatVersion = formatVersion
    self.sessionID = sessionID
    self.events = events
    self.capturePolicy = capturePolicy
    self.lastSequence =
      lastSequence
      ?? events.reduce(0) {
        max($0, $1.gap?.lastSequence ?? $1.sequence)
      }
    self.sequenceOverflowed = sequenceOverflowed
  }

  /// Sequence continuity only. This is not a replayability guarantee.
  public var hasGaps: Bool {
    if sequenceOverflowed { return true }
    // Also fail closed for a session assembled outside the recorder.
    var through: UInt64 = 0
    for event in events {
      if event.kind == .gap || event.gap != nil || through == UInt64.max
        || event.sequence != through + 1
      {
        return true
      }
      through = event.sequence
    }
    return through != lastSequence
  }

  public var hasPayloadOmissions: Bool {
    events.contains { !$0.omittedPayloadKeys.isEmpty }
  }

  /// Redacts sensitive payload bytes while preserving event identity and
  /// explicit payload omissions. Projected payloads are retained as supplied.
  public func redactingSensitivePayloads() -> Self {
    Self(
      formatVersion: formatVersion,
      sessionID: sessionID,
      events: events.map { $0.retainingPayloads { $0.privacy == .projection } },
      capturePolicy: capturePolicy,
      lastSequence: lastSequence,
      sequenceOverflowed: sequenceOverflowed
    )
  }
}

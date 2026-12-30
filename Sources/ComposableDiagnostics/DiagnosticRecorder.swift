import Foundation
import Synchronization

/// Retention limits apply to actual retained domain events and their total
/// sorted-key JSON encoding size (not a claim about exact heap bytes). A
/// snapshot can additionally contain compressed gap markers and session metadata.
public struct DiagnosticRecorderConfiguration: Sendable, Equatable {
  public let maxEventCount: Int
  public let maxRetainedBytes: Int
  public let maxPayloadBytes: Int
  public let maxPayloadsPerEvent: Int
  public let capturePolicy: DiagnosticCapturePolicy

  public init(
    maxEventCount: Int = 2_048,
    maxRetainedBytes: Int = 4 * 1024 * 1024,
    maxPayloadBytes: Int = 128 * 1024,
    capturePolicy: DiagnosticCapturePolicy = .metadataOnly,
    maxPayloadsPerEvent: Int = 64
  ) {
    self.maxEventCount = max(0, maxEventCount)
    self.maxRetainedBytes = max(0, maxRetainedBytes)
    self.maxPayloadBytes = max(0, maxPayloadBytes)
    self.capturePolicy = capturePolicy
    self.maxPayloadsPerEvent = max(0, maxPayloadsPerEvent)
  }
}

/// A bounded, local-only event journal. Recording is synchronous and never
/// invokes a user encoder or sends a network request. Callers encode explicit
/// projections or sensitive values before recording; policy is enforced here.
///
/// A single mutex orders sequence assignment, offsets and retention. Its
/// protected state is a value, and no lock is held across suspension points.
@available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *)
public final class DiagnosticRecorder: Sendable {
  public typealias Configuration = DiagnosticRecorderConfiguration

  private struct Stored: Sendable {
    let event: DiagnosticEvent
    let bytes: Int
  }

  private struct Journal: Sendable {
    var entries: [Stored?] = []
    var head = 0
    var bytes = 0
    var sequence: UInt64 = 0
    var lastOffset: UInt64 = 0
    var sequenceOverflowed = false

    var count: Int { entries.count - head }

    mutating func evictFirst() {
      guard let entry = entries[head] else { return }
      bytes -= entry.bytes
      entries[head] = nil
      head += 1
      // Amortized O(1) eviction. Nil slots release payloads immediately;
      // compact periodically so queue bookkeeping is bounded too.
      if head >= 64, head >= count {
        entries.removeFirst(head)
        head = 0
      }
    }

    mutating func append(_ entry: Stored) {
      entries.append(entry)
      bytes += entry.bytes
    }

    var snapshot: [DiagnosticEvent] {
      entries[head...].compactMap { $0?.event }
    }
  }

  public let configuration: Configuration
  public let sessionID: UUID
  public var capturePolicy: DiagnosticCapturePolicy { configuration.capturePolicy }

  private let origin = ContinuousClock.now
  private let journal = Mutex(Journal())

  public init(configuration: Configuration = .init(), sessionID: UUID = UUID()) {
    self.configuration = configuration
    self.sessionID = sessionID
  }

  /// Records an entry and returns its sequence if retained at this moment.
  /// An oversized payload is omitted, keeping the metadata when possible.
  /// If even the metadata cannot fit (or retention is disabled), returns nil;
  /// the missing sequence is represented explicitly as a gap in snapshots.
  /// Later records can evict an accepted entry.
  @discardableResult
  public func record(
    kind: DiagnosticEventKind,
    storeID: String,
    name: String,
    correlationID: UUID? = nil,
    parentID: UUID? = nil,
    payloads: [String: DiagnosticPayload] = [:]
  ) -> UInt64? {
    // Refuse unbounded input metadata before allocating a selected-payload
    // dictionary. Even omitted keys occupy metadata space in the journal.
    let budget = configuration.maxRetainedBytes
    var metadataRemaining = budget
    var metadataFits =
      configuration.maxEventCount > 0 && budget > 0
      && payloads.count <= configuration.maxPayloadsPerEvent
    for value in [storeID, name] where metadataFits {
      let size = value.utf8.count
      if size <= metadataRemaining {
        metadataRemaining -= size
      } else {
        metadataFits = false
      }
    }

    // Keep only explicitly permitted payloads before entering the mutex.
    var selected: [String: DiagnosticPayload] = [:]
    var omitted: [String] = []
    for (key, payload) in payloads where metadataFits {
      let size = key.utf8.count
      guard size <= metadataRemaining else {
        metadataFits = false
        break
      }
      metadataRemaining -= size
      if kind != .gap,
        configuration.capturePolicy.allows(payload.privacy),
        !payload.typeName.isEmpty,
        payload.data.count <= configuration.maxPayloadBytes,
        payload.data.count <= budget
      {
        selected[key] = payload
      } else {
        omitted.append(key)
      }
    }

    return journal.withLock { state in
      guard state.sequence < UInt64.max else {
        state.sequenceOverflowed = true
        return nil
      }
      state.sequence += 1
      let sequence = state.sequence
      let offset = max(state.lastOffset, elapsedNanoseconds())
      state.lastOffset = offset

      guard metadataFits else { return nil }

      var event = DiagnosticEvent(
        sequence: sequence,
        offsetNanoseconds: offset,
        kind: kind,
        storeID: storeID,
        name: name,
        correlationID: correlationID,
        parentID: parentID,
        payloads: selected,
        omittedPayloadKeys: omitted
      )

      // Do not serialize a collection of payload bytes whose unencoded size
      // alone exceeds the entire journal budget.
      var remaining = budget
      var fits = true
      for (key, payload) in selected {
        for size in [key.utf8.count, payload.typeName.utf8.count, payload.data.count] {
          guard size <= remaining else {
            fits = false
            break
          }
          remaining -= size
        }
        if !fits { break }
      }
      var encodedSize: Int? = fits ? Self.encodedSize(event) : nil
      if encodedSize == nil || (encodedSize ?? 0) > budget {
        event = event.retainingPayloads { _ in false }
        encodedSize = Self.encodedSize(event)
      }
      guard let bytes = encodedSize, bytes <= budget else { return nil }

      while state.count >= configuration.maxEventCount || bytes > budget - state.bytes {
        state.evictFirst()
      }
      state.append(Stored(event: event, bytes: bytes))
      return sequence
    }
  }

  /// Takes one consistent snapshot without blocking on archive encoding.
  public func snapshot() -> DiagnosticSession {
    let captured = journal.withLock { state in
      (events: state.snapshot, lastSequence: state.sequence, overflowed: state.sequenceOverflowed)
    }
    var events: [DiagnosticEvent] = []
    events.reserveCapacity(captured.events.count)
    var through: UInt64 = 0
    var lastOffset: UInt64 = 0
    for event in captured.events {
      if through < UInt64.max, event.sequence > through + 1 {
        events.append(
          .lost(
            from: through + 1,
            through: event.sequence - 1,
            offsetNanoseconds: lastOffset
          )
        )
      }
      events.append(event)
      through = event.gap?.lastSequence ?? event.sequence
      lastOffset = event.offsetNanoseconds
    }
    if through < captured.lastSequence {
      events.append(
        .lost(
          from: through + 1,
          through: captured.lastSequence,
          offsetNanoseconds: lastOffset
        )
      )
    }
    return DiagnosticSession(
      sessionID: sessionID,
      events: events,
      capturePolicy: configuration.capturePolicy,
      lastSequence: captured.lastSequence,
      sequenceOverflowed: captured.overflowed
    )
  }

  private static func encodedSize(_ event: DiagnosticEvent) -> Int? {
    try? DiagnosticJSON.encoder().encode(event).count
  }

  private func elapsedNanoseconds() -> UInt64 {
    let parts = origin.duration(to: .now).components
    guard parts.seconds >= 0 else { return 0 }
    let fractional = UInt64(max(0, parts.attoseconds)) / 1_000_000_000
    let (whole, overflow) = UInt64(parts.seconds).multipliedReportingOverflow(by: 1_000_000_000)
    guard !overflow else { return UInt64.max }
    let (result, additionOverflow) = whole.addingReportingOverflow(fractional)
    return additionOverflow ? UInt64.max : result
  }
}

import Foundation

/// Bounds for explicit local archive import/export. These are separate from the
/// recorder's retention budget because the archive also contains gap markers,
/// JSON/base64 overhead and the session header.
public struct DiagnosticArchiveLimits: Sendable, Equatable {
  public let maxBytes: Int
  public let maxEvents: Int
  public let maxPayloadBytes: Int
  public let maxPayloadsPerEvent: Int

  public init(
    maxBytes: Int = 16 * 1024 * 1024,
    maxEvents: Int = 8_192,
    maxPayloadBytes: Int = 1024 * 1024,
    maxPayloadsPerEvent: Int = 64
  ) {
    self.maxBytes = max(0, maxBytes)
    self.maxEvents = max(0, maxEvents)
    self.maxPayloadBytes = max(0, maxPayloadBytes)
    self.maxPayloadsPerEvent = max(0, maxPayloadsPerEvent)
  }
}

public enum DiagnosticArchiveError: Error, Equatable, Sendable {
  case unsupportedFormatVersion(Int)
  case archiveTooLarge
  case tooManyEvents
  case tooManyPayloads(sequence: UInt64)
  case payloadTooLarge(sequence: UInt64)
  case invalidPayload(sequence: UInt64)
  case invalidTimeline(sequence: UInt64)
  case inconsistentSession
}

/// Versioned, deterministic JSON archives. No file access or transport is
/// implicit. Use this entry point rather than a raw JSONDecoder for imported
/// data so limits and timeline integrity are checked.
public enum DiagnosticArchive {
  private struct Version: Decodable {
    let formatVersion: Int
  }

  /// Sensitive payload bytes are omitted by default, even when the local
  /// recorder was configured to retain them. Exporting raw sensitive values
  /// requires an explicit opt-in. No attempt is made to sanitize metadata
  /// labels or arbitrary caller-defined projections.
  public static func encode(
    _ session: DiagnosticSession,
    includingSensitivePayloads: Bool = false,
    limits: DiagnosticArchiveLimits = .init()
  ) throws -> Data {
    let exported = includingSensitivePayloads ? session : session.redactingSensitivePayloads()
    try validate(exported, limits: limits)
    let data = try DiagnosticJSON.encoder().encode(exported)
    guard data.count <= limits.maxBytes else { throw DiagnosticArchiveError.archiveTooLarge }
    return data
  }

  public static func decode(
    _ data: Data,
    limits: DiagnosticArchiveLimits = .init()
  ) throws -> DiagnosticSession {
    guard data.count <= limits.maxBytes else { throw DiagnosticArchiveError.archiveTooLarge }
    let decoder = JSONDecoder()
    let version = try decoder.decode(Version.self, from: data).formatVersion
    guard version == DiagnosticSession.currentFormatVersion else {
      throw DiagnosticArchiveError.unsupportedFormatVersion(version)
    }
    let session = try decoder.decode(DiagnosticSession.self, from: data)
    try validate(session, limits: limits)
    return session
  }

  /// Validates a manually assembled or imported session before consuming it.
  /// A valid timeline does not imply that the application can replay all events.
  public static func validate(
    _ session: DiagnosticSession,
    limits: DiagnosticArchiveLimits = .init()
  ) throws {
    guard session.formatVersion == DiagnosticSession.currentFormatVersion else {
      throw DiagnosticArchiveError.unsupportedFormatVersion(session.formatVersion)
    }
    guard session.events.count <= limits.maxEvents else {
      throw DiagnosticArchiveError.tooManyEvents
    }
    var through: UInt64 = 0
    var lastOffset: UInt64 = 0
    var remainingBytes = limits.maxBytes

    func account(_ size: Int) throws {
      guard size <= remainingBytes else { throw DiagnosticArchiveError.archiveTooLarge }
      remainingBytes -= size
    }

    for event in session.events {
      let sequence = event.sequence
      guard through < UInt64.max, sequence == through + 1,
        event.offsetNanoseconds >= lastOffset
      else { throw DiagnosticArchiveError.invalidTimeline(sequence: sequence) }
      lastOffset = event.offsetNanoseconds

      if event.kind == .gap {
        guard let gap = event.gap, gap.firstSequence == sequence,
          gap.lastSequence >= sequence, event.payloads.isEmpty
        else { throw DiagnosticArchiveError.invalidTimeline(sequence: sequence) }
        through = gap.lastSequence
      } else {
        guard event.gap == nil else {
          throw DiagnosticArchiveError.invalidTimeline(sequence: sequence)
        }
        through = sequence
      }

      guard event.payloads.count <= limits.maxPayloadsPerEvent,
        event.omittedPayloadKeys.count <= limits.maxPayloadsPerEvent,
        event.payloads.count <= limits.maxPayloadsPerEvent - event.omittedPayloadKeys.count
      else { throw DiagnosticArchiveError.tooManyPayloads(sequence: sequence) }

      let omitted = Set(event.omittedPayloadKeys)
      guard omitted.count == event.omittedPayloadKeys.count,
        omitted.isDisjoint(with: event.payloads.keys)
      else { throw DiagnosticArchiveError.invalidPayload(sequence: sequence) }

      try account(event.storeID.utf8.count)
      try account(event.name.utf8.count)
      for key in omitted { try account(key.utf8.count) }
      for (key, payload) in event.payloads {
        guard payload.data.count <= limits.maxPayloadBytes else {
          throw DiagnosticArchiveError.payloadTooLarge(sequence: sequence)
        }
        try account(key.utf8.count)
        try account(payload.typeName.utf8.count)
        try account(payload.data.count)
        guard !payload.typeName.isEmpty,
          (try? JSONSerialization.jsonObject(with: payload.data, options: .fragmentsAllowed)) != nil
        else { throw DiagnosticArchiveError.invalidPayload(sequence: sequence) }
      }
    }
    guard through == session.lastSequence,
      !session.sequenceOverflowed || through == UInt64.max
    else { throw DiagnosticArchiveError.inconsistentSession }
  }
}

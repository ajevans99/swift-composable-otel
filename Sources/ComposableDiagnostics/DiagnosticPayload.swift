import Foundation

/// Payload retention is opt-in. A projection is a caller-supplied, deliberately
/// reduced value, not a guarantee that a general-purpose redactor removed every
/// secret. Arbitrary Codable values are sensitive unless explicitly projected.
public enum DiagnosticPayloadPrivacy: String, Codable, Sendable, Equatable {
  case projection
  case sensitive
}

public enum DiagnosticPayloadError: Error, Equatable, Sendable {
  /// The requested Swift type differs from the type recorded with the payload.
  /// Reflected type names are diagnostic identifiers, not a cross-version schema.
  case typeMismatch(expected: String, actual: String)
}

/// A local, explicitly encoded JSON value. This type does not own an encoder,
/// decoder, arbitrary Swift object, or transport.
public struct DiagnosticPayload: Codable, Sendable, Equatable {
  public typealias Privacy = DiagnosticPayloadPrivacy

  public let data: Data
  public let typeName: String
  public let privacy: DiagnosticPayloadPrivacy

  public init(data: Data, typeName: String, privacy: DiagnosticPayloadPrivacy = .sensitive) {
    self.data = data
    self.typeName = typeName
    self.privacy = privacy
  }

  /// Encodes a full value as a sensitive local payload. It will not be retained
  /// by the default metadata-only or projection-only recorder.
  public static func encode<T: Encodable & Sendable>(_ value: T) throws -> Self {
    try encode(value, privacy: .sensitive)
  }

  /// Encodes a deliberate projection chosen by the application. Callers must
  /// exclude sensitive fields themselves; this method does not infer redaction.
  public static func encodeProjection<T: Encodable & Sendable>(_ value: T) throws -> Self {
    try encode(value, privacy: .projection)
  }

  private static func encode<T: Encodable & Sendable>(
    _ value: T,
    privacy: DiagnosticPayloadPrivacy
  ) throws -> Self {
    Self(
      data: try DiagnosticJSON.encoder().encode(value),
      typeName: String(reflecting: T.self),
      privacy: privacy
    )
  }

  /// Decodes only the recorded type. A coincidentally compatible Codable shape
  /// is not proof that a payload represents the requested action or state.
  public func decode<T: Decodable & Sendable>(_ type: T.Type = T.self) throws -> T {
    let expected = String(reflecting: type)
    guard typeName == expected else {
      throw DiagnosticPayloadError.typeMismatch(expected: expected, actual: typeName)
    }
    return try JSONDecoder().decode(type, from: data)
  }
}

/// Sorted-key JSON with stable Foundation encoding options. This is deterministic
/// for the same Encodable value, not cryptographic RFC 8785 canonicalization.
/// A custom Encodable implementation can still emit nondeterministic contents.
enum DiagnosticJSON {
  static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }
}

/// This controls the local recorder, not network transport or application logs.
/// Metadata labels should themselves be safe, static strings chosen by the caller.
public enum DiagnosticCapturePolicy: String, Codable, Sendable, Equatable {
  case metadataOnly
  case projectedPayloads
  case localSensitivePayloads

  public func allows(_ privacy: DiagnosticPayloadPrivacy) -> Bool {
    switch (self, privacy) {
    case (.metadataOnly, _), (.projectedPayloads, .sensitive): false
    case (.projectedPayloads, .projection), (.localSensitivePayloads, _): true
    }
  }
}

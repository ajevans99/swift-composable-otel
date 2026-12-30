import Foundation
import Testing

@testable import ComposableDiagnostics

struct DiagnosticPayloadTests {
  private struct Projection: Codable, Sendable, Equatable {
    let count: Int
    let title: String
  }

  @Test func codecsAreDeterministicAndTyped() throws {
    let value = Projection(count: 2, title: "local")
    let sensitive = try DiagnosticPayload.encode(value)
    let projected = try DiagnosticPayload.encodeProjection(value)
    #expect(sensitive.privacy == .sensitive)
    #expect(projected.privacy == .projection)
    #expect(projected.data == sensitive.data)
    #expect(String(data: projected.data, encoding: .utf8) == #"{"count":2,"title":"local"}"#)
    #expect(try projected.decode(Projection.self) == value)
    #expect(throws: DiagnosticPayloadError.self) { try projected.decode(String.self) }
    #expect(
      try DiagnosticPayload.encode(["z": 1, "a": 2]).data
        == DiagnosticPayload.encode(["a": 2, "z": 1]).data
    )
  }
}

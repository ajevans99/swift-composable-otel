import ComposableDiagnostics
import Foundation

/// The recorded invocation identity, not a fresh ID generated during playback.
/// Including the parent prevents one action/effect from consuming another's response.
public struct DependencyInvocation: Equatable, Sendable {
  public let correlationID: UUID
  public let parentID: UUID?
  public let storeID: String
  public let name: String

  public init(correlationID: UUID, parentID: UUID? = nil, storeID: String, name: String) {
    self.correlationID = correlationID
    self.parentID = parentID
    self.storeID = storeID
    self.name = name
  }

  fileprivate init(event: DiagnosticEvent) throws {
    guard let correlationID = event.correlationID else {
      throw ReplayError.missingCorrelation(sequence: event.sequence)
    }
    self.init(
      correlationID: correlationID,
      parentID: event.parentID,
      storeID: event.storeID,
      name: event.name
    )
  }
}

/// A recorded terminal event. Failures are decoded into the caller's recorded error schema
/// (e.g. a Codable error enum or a projected String), not fabricated from live exceptions.
public enum DependencyOutcome<Output: Sendable, Failure: Sendable>: Sendable {
  case success(Output)
  case failure(Failure)
  case cancelled
}

extension DependencyOutcome {
  /// For a recorded error type conforming to Error, reproduce the terminal value,
  /// recorded failure or CancellationError. This never invokes a live dependency.
  public func get() throws -> Output where Failure: Error {
    switch self {
    case let .success(value): return value
    case let .failure(error): throw error
    case .cancelled: throw CancellationError()
    }
  }
}

/// A failure recorded by a dependency adapter. The original projected error payload
/// remains available for explicit decoding; it is not converted to a fabricated live error.
public struct RecordedDependencyFailure: Error, Sendable {
  public let payload: DiagnosticPayload

  public init(payload: DiagnosticPayload) {
    self.payload = payload
  }

  public func decode<Failure: Decodable & Sendable>(_ type: Failure.Type) throws -> Failure {
    try payload.decode(type)
  }
}

public struct RecordedDependency: Sendable {
  public let invocation: DependencyInvocation
  public let started: DiagnosticEvent
  public let terminal: DiagnosticEvent
}

/// Immutable transcript of a store (or of the session), ordered by invocation start.
/// Concurrent calls may terminate in any order: pairing uses correlation identity.
/// Inputs and successful outputs require full local capture; a projected value is not
/// proof that the dependency received or returned that value. A failure may use an
/// explicit typed projection, such as a recorded error message, by caller agreement.
public struct DependencyTranscript: Sendable {
  public let calls: [RecordedDependency]

  public init(timeline: ReplayTimeline, storeID: String? = nil) throws {
    try self.init(events: timeline.events.filter { storeID == nil || $0.storeID == storeID })
  }

  init(events: [DiagnosticEvent]) throws {
    var starts: [UUID: DiagnosticEvent] = [:]
    var terminals: [UUID: DiagnosticEvent] = [:]
    var order: [UUID] = []
    for event in events {
      switch event.kind {
      case .dependencyStarted:
        let identity = try DependencyInvocation(event: event)
        let id = identity.correlationID
        guard starts[id] == nil else { throw ReplayError.dependencyAlreadyStarted(id) }
        _ = try event.replayPayload("input", requireFullCapture: true)
        starts[id] = event
        order.append(id)
      case .dependencyResult, .dependencyFailed, .dependencyCancelled:
        let identity = try DependencyInvocation(event: event)
        let id = identity.correlationID
        guard let start = starts[id] else {
          throw ReplayError.dependencyNotStarted(sequence: event.sequence)
        }
        guard terminals[id] == nil else { throw ReplayError.duplicateCorrelation(id) }
        guard try DependencyInvocation(event: start) == identity else {
          throw ReplayError.dependencyIdentityMismatch(sequence: event.sequence)
        }
        switch event.kind {
        case .dependencyResult: _ = try event.replayPayload("output", requireFullCapture: true)
        case .dependencyFailed: _ = try event.replayPayload("error")
        default: break
        }
        terminals[id] = event
      default: continue
      }
    }
    calls = try order.map { id in
      guard let start = starts[id] else {
        // Constructed from starts, but keep malformed inputs fail-closed rather than trapping.
        throw ReplayError.dependencyNotCompleted(id)
      }
      guard let terminal = terminals[id] else {
        throw ReplayError.dependencyNotCompleted(id)
      }
      return RecordedDependency(
        invocation: try DependencyInvocation(event: start),
        started: start,
        terminal: terminal
      )
    }
  }

  public func makeCursor() -> DependencyReplayCursor { DependencyReplayCursor(transcript: self) }
}

/// Stateful, ordered fixture reader. A mismatch poisons the cursor, so swallowing an error
/// and retrying another request cannot make an incorrect replay appear successful.
public struct DependencyReplayCursor: Sendable {
  public let transcript: DependencyTranscript
  private var index = 0
  private var barrier: ReplayError?

  fileprivate init(transcript: DependencyTranscript) {
    self.transcript = transcript
  }

  public var remainingCount: Int { transcript.calls.count - index }

  public mutating func response<
    Input: Decodable & Equatable & Sendable,
    Output: Decodable & Sendable,
    Failure: Decodable & Sendable
  >(
    to invocation: DependencyInvocation,
    input: Input,
    output: Output.Type,
    failure: Failure.Type
  ) throws -> DependencyOutcome<Output, Failure> {
    if let barrier { throw barrier }
    do {
      guard transcript.calls.indices.contains(index) else {
        throw ReplayError.dependencyTranscriptExhausted
      }
      let call = transcript.calls[index]
      guard call.invocation == invocation else {
        throw ReplayError.dependencyIdentityMismatch(sequence: call.started.sequence)
      }
      let expected = try call.started.replayDecode(
        "input",
        as: Input.self,
        requireFullCapture: true
      )
      guard expected == input else {
        throw ReplayError.dependencyInputMismatch(sequence: call.started.sequence)
      }
      let outcome: DependencyOutcome<Output, Failure>
      switch call.terminal.kind {
      case .dependencyResult:
        outcome = .success(
          try call.terminal.replayDecode("output", as: output, requireFullCapture: true)
        )
      case .dependencyFailed:
        outcome = .failure(try call.terminal.replayDecode("error", as: failure))
      case .dependencyCancelled:
        outcome = .cancelled
      default:
        throw ReplayError.dependencyNotCompleted(invocation.correlationID)
      }
      index += 1
      return outcome
    } catch let error as ReplayError {
      barrier = error
      throw error
    }
  }

  /// Adapter-facing fixture API. Some dependency clients cannot issue the original
  /// invocation UUID; in that case exact recorded invocation order, store, name, payload
  /// type and encoded bytes serve as the identity. Both inputs must be full local
  /// captures. Typed callers should prefer the correlation-aware overload.
  public mutating func response(
    storeID: String,
    name: String,
    input: DiagnosticPayload
  ) throws -> DiagnosticPayload {
    if let barrier { throw barrier }
    do {
      guard transcript.calls.indices.contains(index) else {
        throw ReplayError.dependencyTranscriptExhausted
      }
      let call = transcript.calls[index]
      guard call.invocation.storeID == storeID, call.invocation.name == name else {
        throw ReplayError.dependencyIdentityMismatch(sequence: call.started.sequence)
      }
      let expected = try call.started.replayPayload("input", requireFullCapture: true)
      guard input.privacy == .sensitive, input.typeName == expected.typeName,
        input.data == expected.data
      else {
        throw ReplayError.dependencyInputMismatch(sequence: call.started.sequence)
      }
      switch call.terminal.kind {
      case .dependencyResult:
        let output = try call.terminal.replayPayload("output", requireFullCapture: true)
        index += 1
        return output
      case .dependencyFailed:
        let error = try call.terminal.replayPayload("error")
        index += 1
        throw RecordedDependencyFailure(payload: error)
      case .dependencyCancelled:
        index += 1
        throw CancellationError()
      default:
        throw ReplayError.dependencyNotCompleted(call.invocation.correlationID)
      }
    } catch let error as ReplayError {
      barrier = error
      throw error
    }
  }

  /// A deterministic run is incomplete if any recorded dependency was never consumed.
  public func finish() throws {
    if let barrier { throw barrier }
    guard remainingCount == 0 else {
      throw ReplayError.unconsumedDependencies(
        transcript.calls[index...].map { $0.invocation.correlationID }
      )
    }
  }
}

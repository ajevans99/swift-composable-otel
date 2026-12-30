import ComposableDiagnostics
import Foundation

/// Structural and payload failures are distinct from a reducer producing a different state.
/// A replay barrier is never silently skipped.
public enum ReplayError: Error, Equatable, Sendable {
  case unsupportedFormat(Int)
  case sequenceOverflow
  case invalidSequence(expected: UInt64, actual: UInt64)
  case invalidLastSequence(expected: UInt64, actual: UInt64)
  case nonmonotonicTime(sequence: UInt64)
  case captureGap(sequence: UInt64)
  case sequenceNotFound(UInt64)
  case missingCheckpoint(storeID: String)
  case checkpointWhileActionPending(sequence: UInt64)
  case transitionWithoutCheckpoint(sequence: UInt64)
  case missingPayload(sequence: UInt64, key: String)
  case omittedPayload(sequence: UInt64, key: String)
  case projectedPayload(sequence: UInt64, key: String)
  case invalidPayload(sequence: UInt64, key: String, expectedType: String, actualType: String)
  case missingCorrelation(sequence: UInt64)
  case duplicateCorrelation(UUID)
  case unmatchedAction(sequence: UInt64)
  case unexpectedTransition(sequence: UInt64)
  case actionBeforeCheckpoint(sequence: UInt64)
  case dependencyAlreadyStarted(UUID)
  case dependencyNotStarted(sequence: UInt64)
  case dependencyNotCompleted(UUID)
  case dependencyIdentityMismatch(sequence: UInt64)
  case dependencyInputMismatch(sequence: UInt64)
  case dependencyTranscriptExhausted
  case unconsumedDependencies([UUID])
}

extension DiagnosticEvent {
  func replayPayload(_ key: String, requireFullCapture: Bool = false) throws -> DiagnosticPayload {
    if omittedPayloadKeys.contains(key) {
      throw ReplayError.omittedPayload(sequence: sequence, key: key)
    }
    guard let payload = payloads[key] else {
      throw ReplayError.missingPayload(sequence: sequence, key: key)
    }
    if requireFullCapture, payload.privacy != .sensitive {
      throw ReplayError.projectedPayload(sequence: sequence, key: key)
    }
    return payload
  }

  func replayDecode<T: Decodable & Sendable>(
    _ key: String,
    as type: T.Type,
    requireFullCapture: Bool = false
  ) throws -> T {
    let payload = try replayPayload(key, requireFullCapture: requireFullCapture)
    do {
      return try payload.decode(type)
    } catch {
      throw ReplayError.invalidPayload(
        sequence: sequence,
        key: key,
        expectedType: String(reflecting: type),
        actualType: payload.typeName
      )
    }
  }
}

/// A validated, offline session. It offers full-snapshot reconstruction and recorded
/// action playback without calling a reducer, effects, dependencies, or a live store.
/// Every capture gap invalidates this replay; a UI may still inspect the raw session.
public struct ReplayTimeline: Sendable {
  public let session: DiagnosticSession

  public init(_ session: DiagnosticSession) throws {
    guard session.formatVersion == DiagnosticSession.currentFormatVersion else {
      throw ReplayError.unsupportedFormat(session.formatVersion)
    }
    guard !session.sequenceOverflowed else { throw ReplayError.sequenceOverflow }
    var previousSequence: UInt64 = 0
    var previousOffset: UInt64 = 0
    var checkpointStores: Set<String> = []
    for event in session.events {
      // An explicit gap is useful to report even if it spans several sequence numbers.
      guard event.kind != .gap, event.gap == nil else {
        throw ReplayError.captureGap(sequence: event.sequence)
      }
      guard previousSequence < UInt64.max, event.sequence == previousSequence + 1 else {
        throw ReplayError.invalidSequence(
          expected: previousSequence == UInt64.max ? UInt64.max : previousSequence + 1,
          actual: event.sequence
        )
      }
      guard event.offsetNanoseconds >= previousOffset else {
        throw ReplayError.nonmonotonicTime(sequence: event.sequence)
      }
      previousSequence = event.sequence
      previousOffset = event.offsetNanoseconds
      switch event.kind {
      case .checkpoint:
        _ = try event.replayPayload("state")
        checkpointStores.insert(event.storeID)
      case .action:
        _ = try event.replayPayload("action")
      case .stateTransition:
        guard checkpointStores.contains(event.storeID) else {
          throw ReplayError.transitionWithoutCheckpoint(sequence: event.sequence)
        }
        _ = try event.replayPayload("after")
      default:
        break
      }
    }
    guard previousSequence == session.lastSequence else {
      throw ReplayError.invalidLastSequence(
        expected: previousSequence,
        actual: session.lastSequence
      )
    }
    self.session = session
  }

  public var events: [DiagnosticEvent] { session.events }

  /// A cursor before the first event; advance or seek before asking it for a state.
  public func makeCursor() -> ReplayCursor { ReplayCursor(timeline: self) }

  /// Returns the most recent full snapshot for this store at or before an exact sequence.
  /// Checkpoints reset reconstruction. The replay never patches arbitrary Codable values.
  /// This is an inspection API: a projected snapshot may be incomplete even if it decodes
  /// into State. Only exact reexecution requires full local captures.
  public func state<State: Decodable & Sendable>(
    for storeID: String,
    at sequence: UInt64,
    as type: State.Type
  ) throws -> State {
    guard let index = index(of: sequence) else {
      throw ReplayError.sequenceNotFound(sequence)
    }
    for event in events[...index].reversed() where event.storeID == storeID {
      switch event.kind {
      case .checkpoint: return try event.replayDecode("state", as: type)
      case .stateTransition: return try event.replayDecode("after", as: type)
      default: continue
      }
    }
    throw ReplayError.missingCheckpoint(storeID: storeID)
  }

  /// Recorded action playback only. Actions emitted by effects are already recorded as
  /// action events; this path does not independently execute effect-output events.
  /// Inspect the event payload privacy to distinguish projections from full captures.
  public func recordedActions<Action: Decodable & Sendable>(
    for storeID: String,
    as type: Action.Type
  ) throws -> [RecordedAction<Action>] {
    try events.compactMap { event in
      guard event.storeID == storeID, event.kind == .action else { return nil }
      return RecordedAction(event: event, action: try event.replayDecode("action", as: type))
    }
  }

  fileprivate func index(of sequence: UInt64) -> Int? {
    guard sequence > 0, let index = Int(exactly: sequence - 1), events.indices.contains(index)
    else { return nil }
    return index
  }
}

public struct RecordedAction<Action: Sendable>: Sendable {
  public let event: DiagnosticEvent
  public let action: Action
}

/// An inspection cursor independent from live application state. Moving the cursor has
/// no application side effects.
public struct ReplayCursor: Sendable {
  public let timeline: ReplayTimeline
  private var index: Int?

  fileprivate init(timeline: ReplayTimeline) {
    self.timeline = timeline
  }

  public var event: DiagnosticEvent? {
    index.map { timeline.events[$0] }
  }

  @discardableResult
  public mutating func advance() -> DiagnosticEvent? {
    let next = index.map { $0 + 1 } ?? 0
    guard timeline.events.indices.contains(next) else { return nil }
    index = next
    return timeline.events[next]
  }

  @discardableResult
  public mutating func seek(to sequence: UInt64) throws -> DiagnosticEvent {
    guard let next = timeline.index(of: sequence) else {
      throw ReplayError.sequenceNotFound(sequence)
    }
    index = next
    return timeline.events[next]
  }

  public func state<State: Decodable & Sendable>(
    for storeID: String,
    as type: State.Type
  ) throws -> State {
    guard let event else { throw ReplayError.missingCheckpoint(storeID: storeID) }
    return try timeline.state(for: storeID, at: event.sequence, as: type)
  }
}

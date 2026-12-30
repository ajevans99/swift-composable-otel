import ComposableDiagnostics
import Foundation

/// A mismatch at the first checkpoint or action transition where the re-executed state differs.
public struct ReplayDivergence<State: Sendable>: Sendable {
  public let sequence: UInt64
  public let actionSequence: UInt64?
  public let expected: State
  public let actual: State

  fileprivate init(
    sequence: UInt64,
    actionSequence: UInt64?,
    expected: State,
    actual: State
  ) {
    self.sequence = sequence
    self.actionSequence = actionSequence
    self.expected = expected
    self.actual = actual
  }
}

public enum ReplayResult<State: Sendable>: Sendable {
  case matched(State)
  case diverged(ReplayDivergence<State>)
}

extension ReplayTimeline {
  /// Deterministically re-executes the recorded action sequence with a caller-supplied
  /// synchronous, value-semantic, side-effect-free reducer. The cursor exposes only recorded
  /// typed dependency responses; no live fallback, effect runner, clock, or persistence API
  /// is supplied. Use recorded action playback to inspect concurrent effect scheduling.
  ///
  /// This models the reducer result, not a scheduler replay: recorded effect-output actions
  /// are consumed as actions in the timeline, not emitted a second time. Invocations are
  /// matched in start order even if they completed concurrently. Projected state and
  /// action payloads are not proof of full state and are rejected. Every action requires
  /// a subsequent transition with the same correlation identity; optional before snapshots
  /// and later checkpoints are checked too. A mismatch stops before another action executes.
  public func reexecute<State: Codable & Equatable & Sendable, Action: Decodable & Sendable>(
    storeID: String,
    state: State.Type,
    action: Action.Type,
    reduce: (inout State, RecordedAction<Action>, inout DependencyReplayCursor) throws -> Void
  ) throws -> ReplayResult<State> {
    let storeEvents = events.filter { $0.storeID == storeID }
    guard let initial = storeEvents.first(where: { $0.kind == .checkpoint }) else {
      throw ReplayError.missingCheckpoint(storeID: storeID)
    }
    if let earlier = storeEvents.first(where: {
      $0.sequence < initial.sequence && $0.kind == .action
    }) {
      throw ReplayError.actionBeforeCheckpoint(sequence: earlier.sequence)
    }
    // A dependency crossing the initial checkpoint has no complete fixture in this run.
    let transcript = try DependencyTranscript(events: storeEvents)
    if let earlier = transcript.calls.first(where: { $0.started.sequence < initial.sequence }) {
      throw ReplayError.dependencyIdentityMismatch(sequence: earlier.started.sequence)
    }
    var dependencies = transcript.makeCursor()
    var current = try initial.replayDecode("state", as: state, requireFullCapture: true)
    var pendingAction: DiagnosticEvent?
    var seen: Set<UUID> = []

    for event in storeEvents where event.sequence > initial.sequence {
      switch event.kind {
      case .checkpoint:
        guard pendingAction == nil else {
          throw ReplayError.checkpointWhileActionPending(sequence: event.sequence)
        }
        let expected = try event.replayDecode("state", as: state, requireFullCapture: true)
        if current != expected {
          return .diverged(
            ReplayDivergence(
              sequence: event.sequence,
              actionSequence: nil,
              expected: expected,
              actual: current
            )
          )
        }
      case .action:
        if let pendingAction {
          throw ReplayError.unmatchedAction(sequence: pendingAction.sequence)
        }
        guard let correlation = event.correlationID else {
          throw ReplayError.missingCorrelation(sequence: event.sequence)
        }
        guard seen.insert(correlation).inserted else {
          throw ReplayError.duplicateCorrelation(correlation)
        }
        pendingAction = event
      case .stateTransition:
        guard let pending = pendingAction, event.correlationID == pending.correlationID else {
          throw ReplayError.unexpectedTransition(sequence: event.sequence)
        }
        if event.payloads["before"] != nil || event.omittedPayloadKeys.contains("before") {
          let expected = try event.replayDecode("before", as: state, requireFullCapture: true)
          if expected != current {
            return .diverged(
              ReplayDivergence(
                sequence: event.sequence,
                actionSequence: pending.sequence,
                expected: expected,
                actual: current
              )
            )
          }
        }
        let expected = try event.replayDecode("after", as: state, requireFullCapture: true)
        let decodedAction = try pending.replayDecode("action", as: action, requireFullCapture: true)
        try reduce(
          &current,
          RecordedAction(event: pending, action: decodedAction),
          &dependencies
        )
        if current != expected {
          return .diverged(
            ReplayDivergence(
              sequence: event.sequence,
              actionSequence: pending.sequence,
              expected: expected,
              actual: current
            )
          )
        }
        pendingAction = nil
      default:
        continue
      }
    }
    if let pendingAction { throw ReplayError.unmatchedAction(sequence: pendingAction.sequence) }
    try dependencies.finish()
    return .matched(current)
  }
}

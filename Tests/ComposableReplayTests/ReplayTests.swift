import ComposableDiagnostics
import ComposableReplay
import Foundation
import Testing

private struct Counter: Codable, Equatable, Sendable {
  var value: Int
}

private enum Action: String, Codable, Sendable {
  case increment
  case addFixture
  case noop
}

private enum Failure: String, Codable, Error, Sendable {
  case offline
}

private let store = "counter"
private let firstAction = UUID()
private let secondAction = UUID()
private let firstCall = UUID()
private let secondCall = UUID()
private let thirdCall = UUID()

private func event(
  _ sequence: UInt64,
  _ kind: DiagnosticEventKind,
  name: String = "",
  storeID: String = store,
  id: UUID? = nil,
  parent: UUID? = nil,
  payloads: [String: DiagnosticPayload] = [:],
  omitted: [String] = [],
  offset: UInt64? = nil
) -> DiagnosticEvent {
  DiagnosticEvent(
    sequence: sequence,
    offsetNanoseconds: offset ?? sequence,
    kind: kind,
    storeID: storeID,
    name: name,
    correlationID: id,
    parentID: parent,
    payloads: payloads,
    omittedPayloadKeys: omitted
  )
}

private func timeline(_ events: [DiagnosticEvent]) throws -> ReplayTimeline {
  try ReplayTimeline(DiagnosticSession(events: events))
}

private func checkpoint(_ sequence: UInt64, _ value: Int) throws -> DiagnosticEvent {
  event(sequence, .checkpoint, payloads: ["state": try .encode(Counter(value: value))])
}

private func action(_ sequence: UInt64, _ action: Action, id: UUID) throws -> DiagnosticEvent {
  event(sequence, .action, id: id, payloads: ["action": try .encode(action)])
}

private func transition(_ sequence: UInt64, _ value: Int, id: UUID) throws -> DiagnosticEvent {
  event(sequence, .stateTransition, id: id, payloads: ["after": try .encode(Counter(value: value))])
}

private func dependency(
  _ sequence: UInt64,
  _ kind: DiagnosticEventKind,
  id: UUID,
  parent: UUID? = firstAction,
  name: String = "client",
  payloads: [String: DiagnosticPayload] = [:]
) -> DiagnosticEvent {
  event(sequence, kind, name: name, id: id, parent: parent, payloads: payloads)
}

private func invocation(_ id: UUID, parent: UUID? = firstAction, name: String = "client")
  -> DependencyInvocation
{
  DependencyInvocation(correlationID: id, parentID: parent, storeID: store, name: name)
}

@Test func playbackSeeksSnapshotsAndRecordsActionsWithoutExecutingThem() throws {
  let tape = try timeline([
    checkpoint(1, 10),
    action(2, .increment, id: firstAction),
    event(3, .note, storeID: "other"),
    transition(4, 11, id: firstAction),
    checkpoint(5, 20),
    action(6, .noop, id: secondAction),
    transition(7, 20, id: secondAction),
  ])
  #expect(try tape.state(for: store, at: 3, as: Counter.self).value == 10)
  #expect(try tape.state(for: store, at: 4, as: Counter.self).value == 11)
  #expect(try tape.state(for: store, at: 5, as: Counter.self).value == 20)
  #expect(
    try tape.recordedActions(for: store, as: Action.self).map(\.action) == [.increment, .noop]
  )
  var cursor = tape.makeCursor()
  #expect(throws: ReplayError.missingCheckpoint(storeID: store)) {
    try cursor.state(for: store, as: Counter.self)
  }
  #expect(cursor.advance()?.sequence == 1)
  #expect(try cursor.seek(to: 4).sequence == 4)
  #expect(try cursor.state(for: store, as: Counter.self).value == 11)
  #expect(try cursor.seek(to: 7).sequence == 7)
  #expect(cursor.advance() == nil)
  #expect(throws: ReplayError.sequenceNotFound(8)) { try cursor.seek(to: 8) }
  #expect(cursor.event?.sequence == 7)
  #expect(try cursor.seek(to: 1).sequence == 1)
}

@Test func validatesContinuityVersionTimeAndPayloadAvailability() throws {
  let initial = try checkpoint(1, 0)
  #expect(throws: ReplayError.unsupportedFormat(2)) {
    try ReplayTimeline(DiagnosticSession(formatVersion: 2, events: []))
  }
  #expect(throws: ReplayError.sequenceOverflow) {
    try ReplayTimeline(DiagnosticSession(events: [], sequenceOverflowed: true))
  }
  #expect(throws: ReplayError.invalidSequence(expected: 2, actual: 3)) {
    try timeline([initial, event(3, .note)])
  }
  #expect(throws: ReplayError.invalidLastSequence(expected: 1, actual: 2)) {
    try ReplayTimeline(DiagnosticSession(events: [initial], lastSequence: 2))
  }
  #expect(throws: ReplayError.nonmonotonicTime(sequence: 2)) {
    try timeline([initial, event(2, .note, offset: 0)])
  }
  #expect(throws: ReplayError.captureGap(sequence: 2)) {
    try timeline([initial, event(2, .gap)])
  }
  #expect(throws: ReplayError.omittedPayload(sequence: 1, key: "state")) {
    try ReplayTimeline(DiagnosticSession(events: [initial]).redactingSensitivePayloads())
  }
  #expect(throws: ReplayError.missingPayload(sequence: 2, key: "action")) {
    try timeline([initial, event(2, .action)])
  }
  #expect(throws: ReplayError.transitionWithoutCheckpoint(sequence: 1)) {
    try timeline([transition(1, 0, id: firstAction)])
  }
  #expect(
    throws: ReplayError.invalidPayload(
      sequence: 1,
      key: "state",
      expectedType: String(reflecting: Int.self),
      actualType: String(reflecting: Counter.self)
    )
  ) {
    try timeline([initial]).state(for: store, at: 1, as: Int.self)
  }
}

@Test func typedTranscriptMatchesStartOrderEvenWhenResultsCompleteOutOfOrder() throws {
  let tape = try timeline([
    dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode("one")]),
    dependency(2, .dependencyStarted, id: secondCall, payloads: ["input": try .encode("two")]),
    dependency(3, .dependencyResult, id: secondCall, payloads: ["output": try .encode(2)]),
    dependency(4, .dependencyResult, id: firstCall, payloads: ["output": try .encode(1)]),
    dependency(5, .dependencyStarted, id: thirdCall, payloads: ["input": try .encode("three")]),
    dependency(
      6,
      .dependencyFailed,
      id: thirdCall,
      payloads: ["error": try .encode(Failure.offline)]
    ),
  ])
  var cursor = try DependencyTranscript(timeline: tape, storeID: store).makeCursor()
  let one = try cursor.response(
    to: invocation(firstCall),
    input: "one",
    output: Int.self,
    failure: Failure.self
  )
  #expect(try one.get() == 1)
  let two = try cursor.response(
    to: invocation(secondCall),
    input: "two",
    output: Int.self,
    failure: Failure.self
  )
  #expect(try two.get() == 2)
  let three = try cursor.response(
    to: invocation(thirdCall),
    input: "three",
    output: Int.self,
    failure: Failure.self
  )
  #expect(throws: Failure.offline) { try three.get() }
  try cursor.finish()
}

@Test func dependenciesFailClosedOnMismatchedInputIdentityMissingOrExtraCalls() throws {
  let tape = try timeline([
    dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode(7)]),
    dependency(2, .dependencyResult, id: firstCall, payloads: ["output": try .encode(42)]),
  ])
  let transcript = try DependencyTranscript(timeline: tape)
  var cursor = transcript.makeCursor()
  #expect(throws: ReplayError.unconsumedDependencies([firstCall])) { try cursor.finish() }
  #expect(throws: ReplayError.dependencyInputMismatch(sequence: 1)) {
    try cursor.response(
      to: invocation(firstCall),
      input: 8,
      output: Int.self,
      failure: Failure.self
    )
  }
  // Swallowing a mismatch cannot recover by consuming a different invocation.
  #expect(throws: ReplayError.dependencyInputMismatch(sequence: 1)) {
    try cursor.response(
      to: invocation(firstCall),
      input: 7,
      output: Int.self,
      failure: Failure.self
    )
  }
  #expect(throws: ReplayError.dependencyInputMismatch(sequence: 1)) { try cursor.finish() }

  var other = transcript.makeCursor()
  #expect(throws: ReplayError.dependencyIdentityMismatch(sequence: 1)) {
    try other.response(
      to: invocation(firstCall, parent: secondAction),
      input: 7,
      output: Int.self,
      failure: Failure.self
    )
  }
  var complete = transcript.makeCursor()
  let outcome = try complete.response(
    to: invocation(firstCall),
    input: 7,
    output: Int.self,
    failure: Failure.self
  )
  #expect(try outcome.get() == 42)
  #expect(throws: ReplayError.dependencyTranscriptExhausted) {
    try complete.response(
      to: invocation(firstCall),
      input: 7,
      output: Int.self,
      failure: Failure.self
    )
  }
  #expect(throws: ReplayError.dependencyTranscriptExhausted) { try complete.finish() }

  #expect(throws: ReplayError.dependencyNotCompleted(firstCall)) {
    try DependencyTranscript(
      timeline: timeline([
        dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode(7)])
      ])
    )
  }
  #expect(throws: ReplayError.dependencyNotStarted(sequence: 1)) {
    try DependencyTranscript(
      timeline: timeline([
        dependency(1, .dependencyResult, id: firstCall, payloads: ["output": try .encode(7)])
      ])
    )
  }
}

@Test func rawAdapterReturnsTypedPayloadsAndRecordedFailuresAndCancellation() throws {
  let tape = try timeline([
    dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode("first")]),
    dependency(2, .dependencyResult, id: firstCall, payloads: ["output": try .encode(42)]),
    dependency(3, .dependencyStarted, id: secondCall, payloads: ["input": try .encode("second")]),
    dependency(
      4,
      .dependencyFailed,
      id: secondCall,
      payloads: ["error": try .encode(Failure.offline)]
    ),
    dependency(5, .dependencyStarted, id: thirdCall, payloads: ["input": try .encode("third")]),
    dependency(6, .dependencyCancelled, id: thirdCall),
  ])
  var cursor = try DependencyTranscript(timeline: tape).makeCursor()
  #expect(
    try cursor.response(storeID: store, name: "client", input: .encode("first")).decode(Int.self)
      == 42
  )
  do {
    _ = try cursor.response(storeID: store, name: "client", input: .encode("second"))
    Issue.record("Expected recorded failure")
  } catch let error as RecordedDependencyFailure {
    #expect(try error.decode(Failure.self) == .offline)
  }
  #expect(throws: CancellationError.self) {
    try cursor.response(storeID: store, name: "client", input: .encode("third"))
  }
  try cursor.finish()
}

@Test func reducerReexecutionUsesFixturesAndStopsAtFirstDivergentState() throws {
  let tape = try timeline([
    checkpoint(1, 0),
    action(2, .addFixture, id: firstAction),
    dependency(3, .dependencyStarted, id: firstCall, payloads: ["input": try .encode(3)]),
    dependency(4, .dependencyResult, id: firstCall, payloads: ["output": try .encode(8)]),
    transition(5, 8, id: firstAction),
    action(6, .increment, id: secondAction),
    transition(7, 9, id: secondAction),
  ])
  let matched = try tape.reexecute(storeID: store, state: Counter.self, action: Action.self) {
    state,
    action,
    fixtures in
    switch action.action {
    case .addFixture:
      let recorded = try fixtures.response(
        to: invocation(firstCall, parent: action.event.correlationID),
        input: 3,
        output: Int.self,
        failure: Failure.self
      )
      state.value += try recorded.get()
    case .increment: state.value += 1
    case .noop: break
    }
  }
  guard case let .matched(state) = matched else {
    Issue.record("Expected match")
    return
  }
  #expect(state.value == 9)

  var executed = 0
  let divergent = try tape.reexecute(storeID: store, state: Counter.self, action: Action.self) {
    state,
    _,
    _ in
    executed += 1
    state.value = -1
  }
  guard case let .diverged(divergence) = divergent else {
    Issue.record("Expected divergence")
    return
  }
  #expect(executed == 1)
  #expect(divergence.sequence == 5)
  #expect(divergence.actionSequence == 2)
  #expect(divergence.expected.value == 8)
  #expect(divergence.actual.value == -1)
}

@Test func brokenTransitionAndBeforeMismatchDoNotExecuteReducer() throws {
  let initial = try checkpoint(1, 0)
  let first = try action(2, .increment, id: firstAction)
  var called = false
  #expect(throws: ReplayError.unmatchedAction(sequence: 2)) {
    try timeline([initial, first]).reexecute(
      storeID: store,
      state: Counter.self,
      action: Action.self
    ) {
      _,
      _,
      _ in called = true
    }
  }
  #expect(!called)
  let wrong = event(
    3,
    .stateTransition,
    id: secondAction,
    payloads: ["after": try .encode(Counter(value: 1))]
  )
  #expect(throws: ReplayError.unexpectedTransition(sequence: 3)) {
    try timeline([initial, first, wrong]).reexecute(
      storeID: store,
      state: Counter.self,
      action: Action.self
    ) {
      _,
      _,
      _ in called = true
    }
  }
  #expect(!called)
  let before = event(
    3,
    .stateTransition,
    id: firstAction,
    payloads: ["before": try .encode(Counter(value: 10)), "after": try .encode(Counter(value: 1))]
  )
  let divergent = try timeline([initial, first, before]).reexecute(
    storeID: store,
    state: Counter.self,
    action: Action.self
  ) { _, _, _ in called = true }
  #expect(!called)
  guard case let .diverged(value) = divergent else {
    Issue.record("Expected before-state mismatch")
    return
  }
  #expect(value.actual.value == 0)
  #expect(value.expected.value == 10)
}

@Test func effectOutputIsNotAnExtraActionAndStoresRemainSeparate() throws {
  let effectID = UUID()
  let tape = try timeline([
    checkpoint(1, 0),
    event(2, .checkpoint, storeID: "other", payloads: ["state": try .encode(Counter(value: 100))]),
    action(3, .increment, id: firstAction),
    transition(4, 1, id: firstAction),
    event(5, .effectStarted, id: effectID, parent: firstAction),
    event(
      6,
      .effectOutput,
      id: effectID,
      parent: firstAction,
      payloads: ["action": try .encode(Action.increment)]
    ),
    action(7, .increment, id: secondAction),
    transition(8, 2, id: secondAction),
    event(9, .effectCompleted, id: effectID, parent: firstAction),
  ])
  #expect(try tape.recordedActions(for: store, as: Action.self).map(\.event.sequence) == [3, 7])
  #expect(try tape.state(for: "other", at: 9, as: Counter.self).value == 100)
  let outcome = try tape.reexecute(storeID: store, state: Counter.self, action: Action.self) {
    state,
    _,
    _ in state.value += 1
  }
  guard case let .matched(value) = outcome else {
    Issue.record("Expected match")
    return
  }
  #expect(value.value == 2)
}

@Test func transcriptsRejectRedactionWrongPayloadTypeAndDuplicateTerminal() throws {
  let start = dependency(
    1,
    .dependencyStarted,
    id: firstCall,
    payloads: ["input": try .encode("input")]
  )
  let result = dependency(
    2,
    .dependencyResult,
    id: firstCall,
    payloads: ["output": try .encode("not an Int")]
  )
  let tape = try timeline([start, result])
  let transcript = try DependencyTranscript(timeline: tape)
  var cursor = transcript.makeCursor()
  let error = ReplayError.invalidPayload(
    sequence: 2,
    key: "output",
    expectedType: String(reflecting: Int.self),
    actualType: String(reflecting: String.self)
  )
  #expect(throws: error) {
    try cursor.response(
      to: invocation(firstCall),
      input: "input",
      output: Int.self,
      failure: Failure.self
    )
  }
  #expect(throws: error) { try cursor.finish() }
  #expect(throws: ReplayError.omittedPayload(sequence: 1, key: "input")) {
    try DependencyTranscript(timeline: ReplayTimeline(tape.session.redactingSensitivePayloads()))
  }
  #expect(throws: ReplayError.duplicateCorrelation(firstCall)) {
    try DependencyTranscript(
      timeline: timeline([
        start, result, dependency(3, .dependencyCancelled, id: firstCall),
      ])
    )
  }
}

@Test func reducerCannotReportSuccessWithUnusedDependencyFixtures() throws {
  let tape = try timeline([
    checkpoint(1, 0),
    action(2, .noop, id: firstAction),
    dependency(3, .dependencyStarted, id: firstCall, payloads: ["input": try .encode("in")]),
    dependency(4, .dependencyResult, id: firstCall, payloads: ["output": try .encode(1)]),
    transition(5, 0, id: firstAction),
  ])
  #expect(throws: ReplayError.unconsumedDependencies([firstCall])) {
    try tape.reexecute(storeID: store, state: Counter.self, action: Action.self) { _, _, _ in }
  }
}

@Test func projectionsAreInspectableButNeverEvidenceOfExactReplay() throws {
  let projected = event(
    1,
    .checkpoint,
    payloads: ["state": try .encodeProjection(Counter(value: 0))]
  )
  let tape = try timeline([projected])
  #expect(try tape.state(for: store, at: 1, as: Counter.self).value == 0)
  #expect(throws: ReplayError.projectedPayload(sequence: 1, key: "state")) {
    try tape.reexecute(storeID: store, state: Counter.self, action: Action.self) { _, _, _ in }
  }
  let projectedAction = event(
    2,
    .action,
    id: firstAction,
    payloads: ["action": try .encodeProjection(Action.noop)]
  )
  let exactState = try timeline([
    checkpoint(1, 0), projectedAction, transition(3, 0, id: firstAction),
  ])
  var called = false
  #expect(throws: ReplayError.projectedPayload(sequence: 2, key: "action")) {
    try exactState.reexecute(storeID: store, state: Counter.self, action: Action.self) { _, _, _ in
      called = true
    }
  }
  #expect(!called)
  #expect(throws: ReplayError.projectedPayload(sequence: 1, key: "input")) {
    try DependencyTranscript(
      timeline: timeline([
        dependency(
          1,
          .dependencyStarted,
          id: firstCall,
          payloads: ["input": try .encodeProjection(1)]
        ),
        dependency(2, .dependencyResult, id: firstCall, payloads: ["output": try .encode(2)]),
      ])
    )
  }
  #expect(throws: ReplayError.projectedPayload(sequence: 2, key: "output")) {
    try DependencyTranscript(
      timeline: timeline([
        dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode(1)]),
        dependency(
          2,
          .dependencyResult,
          id: firstCall,
          payloads: ["output": try .encodeProjection(2)]
        ),
      ])
    )
  }
  // A deliberately projected error message can be used as an explicit fixture error schema.
  let failureTape = try timeline([
    dependency(1, .dependencyStarted, id: firstCall, payloads: ["input": try .encode(1)]),
    dependency(
      2,
      .dependencyFailed,
      id: firstCall,
      payloads: ["error": try .encodeProjection("offline")]
    ),
  ])
  var dependencyCursor = try DependencyTranscript(timeline: failureTape).makeCursor()
  let failure = try dependencyCursor.response(
    to: invocation(firstCall),
    input: 1,
    output: Int.self,
    failure: String.self
  )
  guard case let .failure(message) = failure else {
    Issue.record("Expected explicit projected error")
    return
  }
  #expect(message == "offline")
  try dependencyCursor.finish()
}

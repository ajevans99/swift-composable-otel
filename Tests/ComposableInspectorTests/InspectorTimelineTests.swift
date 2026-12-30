import ComposableDiagnostics
import Foundation
import Testing

@testable import ComposableInspector

private func event(
  _ sequence: UInt64,
  _ kind: DiagnosticEventKind,
  store: String = "workout",
  name: String = "testEvent",
  payloads: [String: DiagnosticPayload] = [:],
  omitted: [String] = [],
  gap: DiagnosticGap? = nil
) -> DiagnosticEvent {
  DiagnosticEvent(
    sequence: sequence,
    offsetNanoseconds: sequence * 1_000_000_000,
    kind: kind,
    storeID: store,
    name: name,
    payloads: payloads,
    omittedPayloadKeys: omitted,
    gap: gap
  )
}

@Test
func timelineFiltersMetadataButDoesNotSearchSensitiveValues() throws {
  let secret = try DiagnosticPayload.encode(["apiToken": "never-search-this"])
  let session = DiagnosticSession(events: [
    event(1, .checkpoint, payloads: ["state": secret]),
    event(2, .dependencyStarted, name: "loadWorkout"),
    event(3, .action, store: "settings"),
  ])
  let timeline = InspectorTimeline(session: session)
  #expect(timeline.filtered(.init(query: "never-search-this")).isEmpty)
  #expect(timeline.filtered(.init(query: "loadWorkout")).map(\.sequence) == [2])
  #expect(timeline.filtered(.init(store: "settings")).map(\.sequence) == [3])
  #expect(
    timeline.filtered(.init(kind: DiagnosticEventKind.checkpoint.rawValue)).map(\.sequence) == [1]
  )
  #expect(timeline.stores == ["settings", "workout"])
  #expect(timeline.event(sequence: 2)?.name == "loadWorkout")
}

@Test
func latestCapturedStateNeverCrossesAnUnretainedTransitionOrGap() throws {
  let initial = try DiagnosticPayload.encode(0)
  let newer = try DiagnosticPayload.encode(1)
  let timeline = InspectorTimeline(
    session: DiagnosticSession(events: [
      event(1, .checkpoint, payloads: ["state": initial]),
      event(2, .action),
      event(3, .stateTransition, omitted: ["after"]),
      event(4, .checkpoint, payloads: ["state": newer]),
      event(5, .gap, store: "", gap: .init(firstSequence: 5, lastSequence: 7)),
      event(8, .action),
      event(9, .stateTransition, payloads: ["after": initial]),
    ])
  )
  #expect(timeline.capturedState(at: 2)?.event.sequence == 1)
  #expect(timeline.capturedState(at: 3) == nil)
  #expect(timeline.capturedState(at: 4)?.event.sequence == 4)
  #expect(timeline.capturedState(at: 8) == nil)
  #expect(timeline.capturedState(at: 9)?.event.sequence == 9)
  #expect(timeline.checkpoint(from: 2, forward: true)?.sequence == 4)
  #expect(timeline.checkpoint(from: 8, forward: false)?.sequence == 4)
  #expect(timeline.nextDelay(after: 0) == .seconds(1))
  #expect(timeline.nextDelay(after: 4) == .seconds(2))
}

@Test
func localJSONFormattingIsBoundedAndTimestampsStayMonotonic() {
  #expect(InspectorFormatting.timestamp(61_234_567_890) == "01:01.234")
  #expect(InspectorFormatting.json(Data("123".utf8)) == "123")
  #expect(InspectorFormatting.json(Data(repeating: 32, count: 8), limit: 4).contains("limited"))
}

import ComposableDiagnostics
import Foundation

struct TimelineFilter: Equatable, Sendable {
  var query = ""
  var store: String?
  var kind: String?

  func includes(_ event: DiagnosticEvent) -> Bool {
    if let store, event.storeID != store { return false }
    if let kind, event.kind.rawValue != kind { return false }
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return true }
    // Inspect metadata and payload keys, not the raw values of sensitive payloads.
    let fields =
      [
        event.name, event.storeID, event.kind.rawValue, String(event.sequence),
        event.correlationID?.uuidString ?? "", event.parentID?.uuidString ?? "",
      ] + Array(event.payloads.keys) + event.omittedPayloadKeys
    return fields.contains { $0.localizedCaseInsensitiveContains(query) }
  }
}

struct CapturedState: Sendable {
  let event: DiagnosticEvent
  let payload: DiagnosticPayload
}

struct InspectorTimeline: Sendable {
  let session: DiagnosticSession
  let events: [DiagnosticEvent]
  private let indices: [UInt64: Int]

  init(session: DiagnosticSession) {
    self.session = session
    let sorted = session.events.sorted { $0.sequence < $1.sequence }
    events = sorted
    // The archive decoder validates the sequence. A deterministic first-wins
    // map also protects the inspector from malformed manually constructed input.
    var indices: [UInt64: Int] = [:]
    for (index, event) in sorted.enumerated() where indices[event.sequence] == nil {
      indices[event.sequence] = index
    }
    self.indices = indices
  }

  var stores: [String] {
    Set(events.map(\.storeID).filter { !$0.isEmpty }).sorted()
  }

  var kinds: [String] {
    Set(events.map { $0.kind.rawValue }).sorted()
  }

  func index(of sequence: UInt64?) -> Int? {
    sequence.flatMap { indices[$0] }
  }

  func event(at index: Int) -> DiagnosticEvent? {
    events.indices.contains(index) ? events[index] : nil
  }

  func event(sequence: UInt64?) -> DiagnosticEvent? {
    index(of: sequence).flatMap { event(at: $0) }
  }

  func filtered(_ filter: TimelineFilter) -> [DiagnosticEvent] {
    events.filter { filter.includes($0) }
  }

  /// Latest known state in the selected store, never a new state computation.
  /// Crossing a gap is intentionally forbidden: missing events can change state.
  func capturedState(at sequence: UInt64?) -> CapturedState? {
    guard let index = index(of: sequence), let selected = event(at: index) else { return nil }
    for event in events[...index].reversed() {
      if event.gap != nil { return nil }
      guard event.storeID == selected.storeID else { continue }
      // A transition with missing state makes older captures stale.
      switch event.kind {
      case .checkpoint, .stateTransition:
        let key = event.kind == .checkpoint ? "state" : "after"
        guard let state = event.payloads[key] else { return nil }
        return CapturedState(event: event, payload: state)
      default: continue
      }
    }
    return nil
  }

  /// Returns the nearest preceding or following actual capture, not an invented
  /// checkpoint. The scrub cursor can still visit every event independently.
  func checkpoint(from sequence: UInt64?, forward: Bool) -> DiagnosticEvent? {
    guard !events.isEmpty else { return nil }
    let index = index(of: sequence) ?? (forward ? -1 : events.count)
    if forward {
      return events.dropFirst(index + 1).first(where: Self.isStateCapture)
    } else {
      return events.prefix(index).reversed().first(where: Self.isStateCapture)
    }
  }

  static func isStateCapture(_ event: DiagnosticEvent) -> Bool {
    (event.kind == .checkpoint && event.payloads["state"] != nil)
      || (event.kind == .stateTransition && event.payloads["after"] != nil)
  }

  func nextDelay(after index: Int, speed: Double = 1) -> Duration? {
    guard let current = event(at: index), let next = event(at: index + 1) else { return nil }
    let elapsed =
      next.offsetNanoseconds >= current.offsetNanoseconds
      ? next.offsetNanoseconds - current.offsetNanoseconds : 0
    // Human-readable local timeline playback, not a deterministic time scheduler.
    // Keep dense steps observable and fast-forward idle gaps.
    let seconds = Double(elapsed) / 1_000_000_000 / max(speed, 0.25)
    return .seconds(min(max(seconds, 0.08), 2))
  }
}

enum InspectorFormatting {
  static func timestamp(_ nanoseconds: UInt64) -> String {
    let milliseconds = nanoseconds / 1_000_000
    return String(
      format: "%02llu:%02llu.%03llu",
      milliseconds / 60_000,
      milliseconds / 1000 % 60,
      milliseconds % 1000
    )
  }

  static func title(_ kind: DiagnosticEventKind) -> String { title(kind.rawValue) }

  static func title(_ kind: String) -> String {
    // A presentation-only spelling; the archive's raw kind remains accessible.
    let text = kind.reduce(into: "") { result, character in
      if character.isUppercase, !result.isEmpty { result += " " }
      result.append(character)
    }
    return text.replacingOccurrences(of: "_", with: " ")
      .replacingOccurrences(of: ".", with: " ").capitalized
  }

  static func json(_ data: Data, limit: Int = 128 * 1024) -> String {
    // Limit display work before parsing; a selected payload can contain a large model.
    guard data.count <= limit else {
      return
        "Payload is \(data.count.formatted()) bytes. JSON preview is limited to \(limit.formatted()) bytes."
    }
    if let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
      let pretty = try? JSONSerialization.data(
        withJSONObject: raw,
        options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
      ),
      let string = String(data: pretty, encoding: .utf8)
    {
      return string
    }
    return String(data: data, encoding: .utf8) ?? "(Non UTF-8 data)"
  }
}

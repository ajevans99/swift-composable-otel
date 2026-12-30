import ComposableDiagnostics
import Foundation
import Synchronization

/// Explicitly local controls. Never add this command type to a production
/// network protocol. Restoration is compiled out outside DEBUG.
public enum DiagnosticControl: Codable, Sendable, Equatable {
  case pause
  case restore(DiagnosticPayload)
  case resume
}

public enum DiagnosticProjectionMode: Sendable {
  /// Full values may be collected only by an explicitly sensitive local recorder.
  case sensitive
  /// The host's projection has been reviewed as suitable for the configured sink.
  case projected
}

/// One controller per root store. The recorder and control gate own no app
/// state references. The tiny mutex makes generation changes and first-checkpoint
/// admission linearizable; it never encloses user work.
public final class DiagnosticStoreController: Sendable {
  public let recorder: DiagnosticRecorder
  public let storeID: String
  public let allowsRestore: Bool
  public let projectionMode: DiagnosticProjectionMode
  let cancellationID = UUID()

  private struct Gate: Sendable {
    var generation = UUID()
    var paused = false
    var needsCheckpoint = true
  }
  private let gate = Mutex(Gate())

  public init(
    recorder: DiagnosticRecorder,
    storeID: String,
    allowsRestore: Bool = false,
    projectionMode: DiagnosticProjectionMode = .sensitive
  ) {
    self.recorder = recorder
    self.storeID = storeID
    self.allowsRestore = allowsRestore
    self.projectionMode = projectionMode
  }

  public var isPaused: Bool {
    gate.withLock { $0.paused }
  }

  var generation: UUID {
    gate.withLock { $0.generation }
  }

  func permits(_ generation: UUID) -> Bool {
    gate.withLock { !$0.paused && $0.generation == generation }
  }

  func beginCheckpointIfNeeded() -> Bool {
    gate.withLock {
      guard $0.needsCheckpoint else { return false }
      $0.needsCheckpoint = false
      return true
    }
  }

  func pause() {
    gate.withLock {
      $0.paused = true
      $0.generation = UUID()
    }
  }

  func resume() {
    gate.withLock {
      $0.paused = false
      $0.generation = UUID()
      $0.needsCheckpoint = true
    }
  }

  var mayEncode: Bool {
    switch (recorder.capturePolicy, projectionMode) {
    case (.metadataOnly, _), (.projectedPayloads, .sensitive): false
    case (.projectedPayloads, .projected), (.localSensitivePayloads, _): true
    }
  }

  func capture<T: Encodable & Sendable>(_ value: @autoclosure () -> T) -> DiagnosticPayload? {
    guard mayEncode else { return nil }
    do {
      switch projectionMode {
      case .sensitive: return try DiagnosticPayload.encode(value())
      case .projected: return try DiagnosticPayload.encodeProjection(value())
      }
    } catch {
      return nil
    }
  }

  func emit(
    _ kind: DiagnosticEventKind,
    name: String,
    correlationID: UUID? = nil,
    parentID: UUID? = nil,
    payloads: [String: DiagnosticPayload] = [:]
  ) {
    _ = recorder.record(
      kind: kind,
      storeID: storeID,
      name: name,
      correlationID: correlationID,
      parentID: parentID,
      payloads: payloads
    )
  }
}

struct DiagnosticCausality: Sendable {
  let controller: DiagnosticStoreController
  let generation: UUID
  let id: UUID

  @TaskLocal static var current: Self?
}

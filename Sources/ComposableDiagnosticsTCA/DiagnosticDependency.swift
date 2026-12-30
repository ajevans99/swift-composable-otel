import ComposableDiagnostics
import Foundation

/// An offline replay provider must either return the recorded output or throw.
/// There is deliberately no optional result that could fall through to live work.
public protocol DiagnosticDependencyReplayProvider: Sendable {
  func response(storeID: String, name: String, input: DiagnosticPayload) async throws
    -> DiagnosticPayload
}

public enum DiagnosticDependency {
  private struct ReplayScope: Sendable {
    let storeID: String
    let provider: any DiagnosticDependencyReplayProvider
  }

  @TaskLocal private static var replay: ReplayScope?

  public static func withReplay<T: Sendable>(
    storeID: String,
    provider: any DiagnosticDependencyReplayProvider,
    operation: @Sendable () async throws -> T
  ) async rethrows -> T {
    try await $replay.withValue(.init(storeID: storeID, provider: provider), operation: operation)
  }

  /// Wrap a typed async request/response boundary. Results are captured only in
  /// explicit local-sensitive mode; callers can project fields at separate sinks.
  /// When a replay provider is present, the live closure is never executed.
  public static func call<Input: Codable & Sendable, Output: Codable & Sendable>(
    name: String,
    input: Input,
    operation: @Sendable () async throws -> Output
  ) async throws -> Output {
    if let replay {
      let encoded = try DiagnosticPayload.encode(input)
      return try await replay.provider.response(
        storeID: replay.storeID,
        name: name,
        input: encoded
      ).decode(Output.self)
    }

    guard let context = DiagnosticCausality.current else { return try await operation() }
    let controller = context.controller
    let id = UUID()
    let localCapture = controller.recorder.capturePolicy == .localSensitivePayloads
    let inputPayload = localCapture ? try? DiagnosticPayload.encode(input) : nil
    controller.emit(
      .dependencyStarted,
      name: name,
      correlationID: id,
      parentID: context.id,
      payloads: inputPayload.map { ["input": $0] } ?? [:]
    )

    do {
      guard controller.permits(context.generation), !Task.isCancelled else {
        throw CancellationError()
      }
      let value = try await operation()
      guard controller.permits(context.generation), !Task.isCancelled else {
        throw CancellationError()
      }
      let output = localCapture ? try? DiagnosticPayload.encode(value) : nil
      controller.emit(
        .dependencyResult,
        name: name,
        correlationID: id,
        parentID: context.id,
        payloads: output.map { ["output": $0] } ?? [:]
      )
      return value
    } catch {
      let cancelled = error is CancellationError || Task.isCancelled
      controller.emit(
        cancelled ? .dependencyCancelled : .dependencyFailed,
        name: name,
        correlationID: id,
        parentID: context.id,
        payloads: cancelled ? [:] : diagnosticFailurePayload(error, controller: controller)
      )
      throw error
    }
  }
}

public struct DiagnosticFailure: Codable, Sendable {
  public let typeName: String
  public let message: String?
}

func diagnosticFailurePayload(
  _ error: any Error,
  controller: DiagnosticStoreController
) -> [String: DiagnosticPayload] {
  guard controller.recorder.capturePolicy == .localSensitivePayloads else { return [:] }
  let failure = DiagnosticFailure(
    typeName: String(reflecting: type(of: error)),
    message: String(describing: error)
  )
  return (try? DiagnosticPayload.encode(failure)).map { ["error": $0] } ?? [:]
}

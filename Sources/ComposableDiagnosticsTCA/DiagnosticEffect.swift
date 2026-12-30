#if canImport(ComposableArchitecture)
  import ComposableArchitecture
  import ComposableDiagnostics
  import Foundation

  extension Effect where Action: Codable & Sendable {
    /// Records an explicitly wrapped effect and actions emitted through its public
    /// TCA Send value. Arbitrary unwrapped effects cannot be observed universally.
    public static func diagnosticRun(
      name: String,
      priority: TaskPriority? = nil,
      operation: @escaping @Sendable (Send<Action>) async throws -> Void,
      catch handler: (@Sendable (any Error, Send<Action>) async -> Void)? = nil
    ) -> Self {
      diagnosticRun(
        name: name,
        priority: priority,
        captureInput: { _ in nil },
        operation: operation,
        catch: handler
      )
    }

    /// Supply explicit typed input to describe captured values in an effect.
    /// Input is encoded only when the local-sensitive policy is active.
    public static func diagnosticRun<Input: Codable & Sendable>(
      name: String,
      input: Input,
      priority: TaskPriority? = nil,
      operation: @escaping @Sendable (Send<Action>) async throws -> Void,
      catch handler: (@Sendable (any Error, Send<Action>) async -> Void)? = nil
    ) -> Self {
      diagnosticRun(
        name: name,
        priority: priority,
        captureInput: { controller in
          guard controller.recorder.capturePolicy == .localSensitivePayloads else { return nil }
          return try? DiagnosticPayload.encode(input)
        },
        operation: operation,
        catch: handler
      )
    }

    private static func diagnosticRun(
      name: String,
      priority: TaskPriority?,
      captureInput: @escaping @Sendable (DiagnosticStoreController) -> DiagnosticPayload?,
      operation: @escaping @Sendable (Send<Action>) async throws -> Void,
      catch handler: (@Sendable (any Error, Send<Action>) async -> Void)?
    ) -> Self {
      let captured = DiagnosticCausality.current
      // Without instrumentation, preserve ordinary TCA behavior exactly.
      guard let captured else {
        return .run(priority: priority, name: name, operation: operation, catch: handler)
      }

      return .run(priority: priority, name: name) { send in
        let controller = captured.controller
        let effectID = UUID()
        let context = DiagnosticCausality(
          controller: controller,
          generation: captured.generation,
          id: effectID
        )
        let input = captureInput(controller)
        controller.emit(
          .effectStarted,
          name: name,
          correlationID: effectID,
          parentID: captured.id,
          payloads: input.map { ["input": $0] } ?? [:]
        )

        guard controller.permits(captured.generation), !Task.isCancelled else {
          controller.emit(
            .effectCancelled,
            name: name,
            correlationID: effectID,
            parentID: captured.id
          )
          return
        }

        let tracedSend = await Send<Action> { action in
          guard controller.permits(captured.generation), !Task.isCancelled else { return }
          // Raw Action is not a host-reviewed projection. Record only in explicit
          // local-sensitive mode, never in projected or metadata-only mode.
          let payload =
            controller.recorder.capturePolicy == .localSensitivePayloads
            ? try? DiagnosticPayload.encode(action) : nil
          controller.emit(
            .effectOutput,
            name: name,
            correlationID: effectID,
            parentID: captured.id,
            payloads: payload.map { ["action": $0] } ?? [:]
          )
          DiagnosticCausality.$current.withValue(context) { send(action) }
        }

        do {
          try await DiagnosticCausality.$current.withValue(context) {
            try await operation(tracedSend)
          }
          let kind: DiagnosticEventKind =
            Task.isCancelled || !controller.permits(captured.generation)
            ? .effectCancelled : .effectCompleted
          controller.emit(kind, name: name, correlationID: effectID, parentID: captured.id)
        } catch {
          if error is CancellationError || Task.isCancelled
            || !controller.permits(captured.generation)
          {
            controller.emit(
              .effectCancelled,
              name: name,
              correlationID: effectID,
              parentID: captured.id
            )
            throw CancellationError()
          } else {
            if let handler {
              await DiagnosticCausality.$current.withValue(context) {
                await handler(error, tracedSend)
              }
            }
            controller.emit(
              .effectFailed,
              name: name,
              correlationID: effectID,
              parentID: captured.id,
              payloads: diagnosticFailurePayload(error, controller: controller)
            )
            // Preserve TCA's existing unhandled-error reporting for effects with
            // no catch handler. The custom handler uses the instrumented Send.
            if handler == nil { throw error }
          }
        }
      }
    }
  }

#endif

#if canImport(ComposableArchitecture)
  import ComposableArchitecture
  import ComposableDiagnostics
  import ComposableDiagnosticsTCA
  import Foundation
  import Testing

  @MainActor
  struct DiagnosticsReducerTests {
    enum Action: Codable, Sendable, Equatable {
      case increment
      case fetch
      case received(Int)
      case control(DiagnosticControl)

      var name: String {
        switch self {
        case .increment: "increment"
        case .fetch: "fetch"
        case .received: "received"
        case .control: "control"
        }
      }
    }

    struct Counter: Reducer {
      func _reduce(into state: inout Int, action: Action) -> Effect<Action> {
        switch action {
        case .increment:
          state += 1
          return .none
        case .fetch:
          return .diagnosticRun(name: "load", input: 21) { send in
            let result: Int = try await DiagnosticDependency.call(name: "double", input: 21) { 42 }
            await send(.received(result))
          }
        case .received(let result):
          state = result
          return .none
        case .control:
          return .none
        }
      }
    }

    @Test func recordsStateEffectsAndDependencyResults() async throws {
      let recorder = DiagnosticRecorder(
        configuration: .init(capturePolicy: .localSensitivePayloads)
      )
      let controller = DiagnosticStoreController(recorder: recorder, storeID: "counter")
      let store = TestStore(initialState: 0) {
        Counter().diagnostics(
          controller,
          actionName: \.name,
          state: { $0 },
          action: { $0 }
        )
      }
      await store.send(.increment) { $0 = 1 }
      await store.send(.fetch)
      await store.receive(.received(42)) { $0 = 42 }
      await store.finish()
      let events = recorder.snapshot().events
      #expect(events.contains { $0.kind == .checkpoint })
      #expect(events.contains { $0.kind == .effectStarted })
      #expect(events.contains { $0.kind == .effectOutput })
      #expect(events.contains { $0.kind == .effectCompleted })
      #expect(events.contains { $0.kind == .dependencyResult })
      let transition = try #require(events.last { $0.kind == .stateTransition })
      let after = try #require(transition.payloads["after"])
      #expect(try after.decode(Int.self) == 42)
    }

    #if DEBUG
      @Test func debugRestoreQuarantinesActionsUntilResume() async throws {
        let recorder = DiagnosticRecorder(
          configuration: .init(capturePolicy: .localSensitivePayloads)
        )
        let controller = DiagnosticStoreController(
          recorder: recorder,
          storeID: "counter",
          allowsRestore: true
        )
        let store = TestStore(initialState: 0) {
          Counter().diagnostics(
            controller,
            actionName: \.name,
            state: { $0 },
            action: { $0 },
            control: {
              if case .control(let command) = $0 { return command }
              return nil
            },
            restore: { $0 = $1 }
          )
        }
        await store.send(.increment) { $0 = 1 }
        let checkpoint = try DiagnosticPayload.encode(10)
        await store.send(.control(.restore(checkpoint))) { $0 = 10 }
        #expect(controller.isPaused)
        await store.send(.increment)
        await store.send(.control(.resume))
        #expect(!controller.isPaused)
        await store.send(.increment) { $0 = 11 }
      }
    #endif
  }
#endif

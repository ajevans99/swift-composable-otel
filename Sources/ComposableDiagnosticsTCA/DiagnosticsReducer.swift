#if canImport(ComposableArchitecture)
  import ComposableArchitecture
  import ComposableDiagnostics
  import Foundation

  /// Reducer instrumentation using TCA's reducer and effect APIs, not Store
  /// reflection. The state and action projections are always selected by the host.
  public struct DiagnosticsReducer<
    Base: Reducer,
    StateSnapshot: Codable & Sendable,
    ActionSnapshot: Codable & Sendable
  >: Reducer {
    private let base: Base
    private let controller: DiagnosticStoreController
    private let actionName: @Sendable (Base.Action) -> String
    private let stateSnapshot: @Sendable (Base.State) -> StateSnapshot
    private let actionSnapshot: @Sendable (Base.Action) -> ActionSnapshot
    private let control: @Sendable (Base.Action) -> DiagnosticControl?
    private let restore: (@Sendable (inout Base.State, StateSnapshot) -> Void)?

    init(
      base: Base,
      controller: DiagnosticStoreController,
      actionName: @escaping @Sendable (Base.Action) -> String,
      stateSnapshot: @escaping @Sendable (Base.State) -> StateSnapshot,
      actionSnapshot: @escaping @Sendable (Base.Action) -> ActionSnapshot,
      control: @escaping @Sendable (Base.Action) -> DiagnosticControl?,
      restore: (@Sendable (inout Base.State, StateSnapshot) -> Void)?
    ) {
      self.base = base
      self.controller = controller
      self.actionName = actionName
      self.stateSnapshot = stateSnapshot
      self.actionSnapshot = actionSnapshot
      self.control = control
      self.restore = restore
    }

    public func _reduce(into state: inout Base.State, action: Base.Action) -> Effect<Base.Action> {
      if let command = control(action) {
        return handle(command, state: &state)
      }

      guard !controller.isPaused else {
        controller.emit(.note, name: "debug.action.quarantined")
        return .none
      }

      let id = UUID()
      let parent = DiagnosticCausality.current?.id
      let name = actionName(action)
      let before = controller.capture(stateSnapshot(state))
      let capturedAction = controller.capture(actionSnapshot(action))

      if controller.beginCheckpointIfNeeded() {
        controller.emit(
          .checkpoint,
          name: "initial-state",
          payloads: before.map { ["state": $0] } ?? [:]
        )
      }
      controller.emit(
        .action,
        name: name,
        correlationID: id,
        parentID: parent,
        payloads: capturedAction.map { ["action": $0] } ?? [:]
      )

      let context = DiagnosticCausality(
        controller: controller,
        generation: controller.generation,
        id: id
      )
      let effect = DiagnosticCausality.$current.withValue(context) {
        base._reduce(into: &state, action: action)
      }

      let after = controller.capture(stateSnapshot(state))
      var payloads: [String: DiagnosticPayload] = [:]
      if let before { payloads["before"] = before }
      if let after { payloads["after"] = after }
      controller.emit(
        .stateTransition,
        name: name,
        correlationID: id,
        parentID: parent,
        payloads: payloads
      )

      // The wrapper owns only effects returned through this reducer. Cancellation
      // cannot undo an external side effect already performed or detached work.
      #if DEBUG
        return controller.allowsRestore ? effect.cancellable(id: controller.cancellationID) : effect
      #else
        return effect
      #endif
    }

    private func handle(_ command: DiagnosticControl, state: inout Base.State) -> Effect<
      Base.Action
    > {
      #if DEBUG
        guard controller.allowsRestore else {
          controller.emit(.note, name: "debug.control.denied")
          return .none
        }
        switch command {
        case .pause:
          controller.pause()
          controller.emit(.note, name: "debug.pause")
          return .cancel(id: controller.cancellationID)
        case .resume:
          controller.resume()
          controller.emit(.note, name: "debug.resume")
          return .none
        case .restore(let payload):
          guard payload.privacy == .sensitive, let restore,
            let value = try? payload.decode(StateSnapshot.self)
          else {
            controller.emit(.note, name: "debug.restore.rejected")
            return .none
          }
          controller.pause()
          restore(&state, value)
          let snapshot = controller.capture(stateSnapshot(state))
          controller.emit(
            .checkpoint,
            name: "debug.restore",
            payloads: snapshot.map { ["state": $0] } ?? [:]
          )
          return .cancel(id: controller.cancellationID)
        }
      #else
        controller.emit(.note, name: "debug.control.unavailable")
        return .none
      #endif
    }
  }

  extension Reducer {
    /// Use value projections, not reference-bearing app state captured for later
    /// encoding. Snapshots are encoded synchronously before/after reduction so
    /// subsequent mutations cannot change historical data. Limit expensive payloads.
    public func diagnostics<StateSnapshot: Codable & Sendable, ActionSnapshot: Codable & Sendable>(
      _ controller: DiagnosticStoreController,
      actionName: @escaping @Sendable (Action) -> String,
      state: @escaping @Sendable (State) -> StateSnapshot,
      action: @escaping @Sendable (Action) -> ActionSnapshot,
      control: @escaping @Sendable (Action) -> DiagnosticControl? = { _ in nil },
      restore: (@Sendable (inout State, StateSnapshot) -> Void)? = nil
    ) -> DiagnosticsReducer<Self, StateSnapshot, ActionSnapshot> {
      DiagnosticsReducer(
        base: self,
        controller: controller,
        actionName: actionName,
        stateSnapshot: state,
        actionSnapshot: action,
        control: control,
        restore: restore
      )
    }
  }
#endif

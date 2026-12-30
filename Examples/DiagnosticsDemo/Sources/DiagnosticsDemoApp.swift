import ComposableArchitecture
import ComposableDiagnostics
import ComposableDiagnosticsTCA
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DemoModel {
  let recorder = DiagnosticRecorder(configuration: .init(capturePolicy: .localSensitivePayloads))
  let controller: DiagnosticStoreController
  let store: StoreOf<DemoFeature>
  #if DEBUG && targetEnvironment(simulator)
  var mailboxActive = false
  var smokeHasRun = false
  #endif

  init() {
    let controller = DiagnosticStoreController(
      recorder: recorder, storeID: "demo", allowsRestore: true
    )
    self.controller = controller
    store = Store(initialState: DemoFeature.State()) {
      DemoFeature().diagnostics(
        controller,
        actionName: { $0.diagnosticName },
        state: { $0 },
        action: { $0 },
        control: { action in
          if case let .debug(command) = action { command } else { nil }
        },
        restore: { state, restored in state = restored }
      )
    }
  }
}

@main
struct DiagnosticsDemoApp: App {
  @State private var model = DemoModel()

  var body: some Scene {
    WindowGroup {
      DemoView(model: model)
    }
  }
}

struct DemoView: View {
  let model: DemoModel
  @State private var export: SessionDocument?
  @State private var isExporting = false
  @State private var error: String?
  @State private var paused = false
  @State private var smokeRunning = false
  #if DEBUG && targetEnvironment(simulator)
  @State private var mailboxStatus = "Starting local control…"
  #endif

  var body: some View {
    NavigationStack {
      List {
        Section("Counter") {
          HStack {
            Button("−") { model.store.send(.decrement) }
              .accessibilityIdentifier("counter.decrement")
            Spacer()
            Text(model.store.count.formatted())
              .font(.title.monospacedDigit())
              .accessibilityIdentifier("counter.value")
            Spacer()
            Button("+") { model.store.send(.increment) }
              .accessibilityIdentifier("counter.increment")
          }
          .buttonStyle(.borderless)
          .disabled(paused || smokeRunning)
        }
        Section("Stale response race") {
          Text("Send A followed by B. A takes 2 seconds; B takes 250 ms.")
            .font(.footnote)
          HStack {
            Button("Search A") { model.store.send(.searchTapped("A")) }
              .accessibilityIdentifier("search.a")
            Button("Search B") { model.store.send(.searchTapped("B")) }
              .accessibilityIdentifier("search.b")
          }
          .buttonStyle(.borderless)
          .disabled(paused || smokeRunning)
          LabeledContent("Selected query", value: model.store.query.isEmpty ? "—" : model.store.query)
          LabeledContent("Returned query", value: model.store.resultQuery.isEmpty ? "—" : model.store.resultQuery)
          LabeledContent("State pending count", value: model.store.pending.formatted())
          if model.store.isStale {
            Label("Stale response overwrote the latest result", systemImage: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
              .accessibilityIdentifier("search.stale")
          }
          ForEach(model.store.results, id: \.self) { Text($0) }
        }
        Section("Local diagnostics") {
          #if DEBUG && targetEnvironment(simulator)
          Text(mailboxStatus)
            .font(.caption)
            .accessibilityIdentifier("diagnostics.mailbox")
          #endif
          Text("Synthetic values only. This explicitly records local payloads; nothing is transmitted.")
            .font(.footnote)
          #if !DEBUG
          Text("State restoration is available in Debug builds only.")
            .font(.caption)
          #endif
          HStack {
            Button(paused ? "Resume" : "Pause") {
              model.store.send(.debug(paused ? .resume : .pause))
              paused = model.controller.isPaused
            }
            .accessibilityIdentifier("diagnostics.pause")
            .disabled(smokeRunning)
            Spacer()
            Button("Export JSON", action: exportSession)
              .accessibilityIdentifier("diagnostics.export")
          }
          .buttonStyle(.borderless)
          Text("Pause, then restore any captured state below. Restore cancels current effects and preserves historical state, including pending counts. Resume to send new actions. This does not replay effects.")
            .font(.caption)
          TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let events = model.recorder.snapshot().events
            Text("\(events.count) recorded events")
              .font(.caption.monospacedDigit())
              .accessibilityIdentifier("diagnostics.count")
            ForEach(events.reversed(), id: \.sequence) { event in
              VStack(alignment: .leading, spacing: 6) {
                Text("#\(event.sequence) · \(String(describing: event.kind))")
                  .font(.caption.monospaced())
                Text("\(Double(event.offsetNanoseconds) / 1_000_000, specifier: "%.1f") ms")
                  .foregroundStyle(.secondary).font(.caption)
                if let payload = event.payloads["state"] ?? event.payloads["after"],
                   let state = try? payload.decode(DemoFeature.State.self) {
                  Text("Counter: \(state.count) · Query: \(state.query.isEmpty ? "—" : state.query) · Returned: \(state.resultQuery.isEmpty ? "—" : state.resultQuery)")
                    .font(.caption)
                  Button("Restore this state") {
                    model.store.send(.debug(.restore(payload)))
                    paused = model.controller.isPaused
                  }
                  .disabled(!paused || smokeRunning)
                  .accessibilityIdentifier("diagnostics.restore.\(event.sequence)")
                }
              }
            }
          }
        }
      }
      .navigationTitle("Diagnostics Demo")
      #if DEBUG && targetEnvironment(simulator)
      .task { await runMailbox() }
      #endif
      .fileExporter(
        isPresented: $isExporting, document: export,
        contentType: .json, defaultFilename: "diagnostics-demo.json"
      ) { result in
        if case let .failure(failure) = result { error = failure.localizedDescription }
      }
      .alert("Export failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK", role: .cancel) { error = nil }
      } message: {
        Text(error ?? "")
      }
    }
  }

  #if DEBUG && targetEnvironment(simulator)
  /// A single local mailbox per live demo Store. No production or device listeners.
  @MainActor
  private func runMailbox() async {
    guard !model.mailboxActive, let bundleID = Bundle.main.bundleIdentifier else { return }
    model.mailboxActive = true
    defer { model.mailboxActive = false }
    let directory = URL.documentsDirectory.appending(
      path: DiagnosticSimulatorMailbox.directoryName, directoryHint: .isDirectory
    )
    let mailbox = DiagnosticSimulatorMailbox(directory: directory)
    do {
      let marker = try mailbox.start(storeID: model.controller.storeID, bundleID: bundleID)
      defer { try? mailbox.stop(marker: marker) }
      guard marker.bundleID == bundleID, marker.storeID == model.controller.storeID else {
        mailboxStatus = "Simulator-local control unavailable"
        return
      }
      mailboxStatus = "Simulator-local control ready"
      if ProcessInfo.processInfo.arguments.contains("-DiagnosticsDemoSmoke"), !model.smokeHasRun {
        model.smokeHasRun = true
        try await runSyntheticSmoke()
      }
      while !Task.isCancelled {
        if let command = try mailbox.nextCommand(marker: marker) {
          try process(command, marker: marker, mailbox: mailbox)
        }
        try await Task.sleep(for: .milliseconds(250))
      }
    } catch is CancellationError {
      mailboxStatus = "Simulator-local control stopped"
    } catch {
      // Don't log snapshots, file contents, or untrusted command messages.
      // Stop the session on I/O failure rather than repeating an unacknowledged restore.
      mailboxStatus = "Simulator-local control unavailable"
    }
  }

  /// Explicit opt-in for the simulator CI harness; default interactive launch
  /// never runs this scenario or writes a smoke archive.
  @MainActor
  private func runSyntheticSmoke() async throws {
    let proof = URL.documentsDirectory.appending(path: "diagnostics-smoke.json")
    // Only this fixed synthetic demo artifact is removed, never user exports.
    if FileManager.default.fileExists(atPath: proof.path) {
      try FileManager.default.removeItem(at: proof)
    }
    smokeRunning = true
    defer { smokeRunning = false }
    mailboxStatus = "Running synthetic smoke scenario"
    guard model.store.withState({ $0 == DemoFeature.State() }), !model.controller.isPaused else {
      mailboxStatus = "Synthetic smoke verification failed"
      return
    }

    model.store.send(.increment)
    model.store.send(.increment)
    model.store.send(.searchTapped("A"))
    try await Task.sleep(for: .milliseconds(100))
    model.store.send(.searchTapped("B"))
    try await Task.sleep(for: .milliseconds(2_300))
    try Task.checkCancellation()

    let reproduced = model.store.withState { state in
      state.count == 2 && state.query == "B" && state.resultQuery == "A"
        && state.pending == 0 && state.isStale
        && state.results == MockSearch.results(for: "A")
    }
    guard reproduced else {
      // Do not write an archive which could be mistaken for successful proof.
      mailboxStatus = "Synthetic smoke verification failed"
      return
    }
    let archive = try DiagnosticArchive.encode(
      model.recorder.snapshot(), includingSensitivePayloads: true
    )
    try archive.write(to: proof, options: .atomic)
    mailboxStatus = "Synthetic smoke verified; local archive ready"
  }

  @MainActor
  private func process(
    _ command: DiagnosticSimulatorCommand,
    marker: DiagnosticSimulatorMarker,
    mailbox: DiagnosticSimulatorMailbox
  ) throws {
    guard command.nonce == marker.nonce, command.storeID == model.controller.storeID else {
      try mailbox.complete(command: command, status: .rejected, message: "Marker mismatch")
      return
    }
    let applied: Bool
    switch command.kind {
    case .pause:
      model.store.send(.debug(.pause))
      applied = model.controller.isPaused
    case .resume:
      model.store.send(.debug(.resume))
      applied = !model.controller.isPaused
    case .restore:
      guard let payload = command.snapshot,
        let expected = try? payload.decode(DemoFeature.State.self)
      else {
        try mailbox.complete(command: command, status: .rejected, message: "Invalid demo state")
        return
      }
      model.store.send(.debug(.restore(payload)))
      applied = model.controller.isPaused && model.store.withState { $0 == expected }
    }
    paused = model.controller.isPaused
    try mailbox.complete(
      command: command,
      status: applied ? .applied : .rejected,
      message: applied ? "Applied by demo Store" : "Store state did not match command"
    )
    mailboxStatus = applied ? "Simulator-local command applied" : "Simulator-local command rejected"
  }
  #endif

  private func exportSession() {
    do {
      let data = try DiagnosticArchive.encode(model.recorder.snapshot(), includingSensitivePayloads: true)
      export = SessionDocument(data: data)
      isExporting = true
    } catch {
      self.error = error.localizedDescription
    }
  }
}

struct SessionDocument: FileDocument {
  static var readableContentTypes: [UTType] { [.json] }
  var data: Data

  init(data: Data) { self.data = data }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else {
      throw CocoaError(.fileReadCorruptFile)
    }
    self.data = data
  }

  func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

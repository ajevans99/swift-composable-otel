#if os(macOS)
  import AppKit
  import ComposableDiagnostics
  import Foundation
  import Observation
  import SwiftUI
  import UniformTypeIdentifiers

  @MainActor
  @Observable
  final class SimulatorPanelModel {
    var selectedID: UUID? {
      didSet {
        if oldValue != selectedID {
          image = nil
          previewTimestamp = nil
          autoRefresh = false
          connectedMarker = nil
          controlStatus = nil
        }
      }
    }
    var bundleIdentifier = "" {
      didSet {
        if oldValue != bundleIdentifier {
          connectedMarker = nil
          controlStatus = nil
        }
      }
    }
    var autoRefresh = false
    private(set) var devices: [SimulatorDevice] = []
    private(set) var appURL: URL?
    private(set) var image: NSImage?
    private(set) var previewTimestamp: Date?
    private(set) var status: String?
    private(set) var error: String?
    private(set) var isBusy = false
    private(set) var isCapturing = false
    private(set) var connectedMarker: DiagnosticSimulatorMarker?
    private(set) var controlStatus: String?
    private let cli = SimulatorCLI()

    var device: SimulatorDevice? { devices.first { $0.id == selectedID } }
    var canLaunch: Bool {
      device?.isBooted == true && SimulatorBundleIdentifier(bundleIdentifier) != nil
    }

    func connectionMatches(storeID: String?) -> Bool {
      guard let connectedMarker, let storeID,
        let bundle = SimulatorBundleIdentifier(bundleIdentifier)
      else { return false }
      return connectedMarker.storeID == storeID && connectedMarker.bundleID == bundle.value
    }

    func checkConnection(storeID: String) async {
      guard let device, device.isBooted, let bundle = SimulatorBundleIdentifier(bundleIdentifier)
      else { return }
      connectedMarker = nil
      controlStatus = nil
      await perform {
        let container = try await self.cli.dataContainer(device.id, bundleIdentifier: bundle)
        let mailbox = try SimulatorControlTarget.mailbox(in: container)
        let marker = try SimulatorControlTarget.verify(
          mailbox: mailbox,
          bundle: bundle,
          storeID: storeID
        )
        guard self.selectedID == device.id, self.bundleIdentifier == bundle.value else {
          throw SimulatorControlTargetError.changedTarget
        }
        self.connectedMarker = marker
        self.controlStatus = "Connected to debug store \(marker.storeID)."
      }
    }

    func control(
      kind: DiagnosticSimulatorCommand.Kind,
      storeID: String,
      capturedState: CapturedState? = nil,
      expectedDeviceID: UUID,
      expectedBundleIdentifier: SimulatorBundleIdentifier
    ) async {
      guard let device, device.isBooted, device.id == expectedDeviceID,
        bundleIdentifier == expectedBundleIdentifier.value,
        let previousMarker = connectedMarker,
        connectionMatches(storeID: storeID)
      else {
        error = SimulatorControlTargetError.changedTarget.localizedDescription
        return
      }
      controlStatus = nil
      await perform {
        let container = try await self.cli.dataContainer(
          device.id,
          bundleIdentifier: expectedBundleIdentifier
        )
        let mailbox = try SimulatorControlTarget.mailbox(in: container)
        let marker = try SimulatorControlTarget.verify(
          mailbox: mailbox,
          bundle: expectedBundleIdentifier,
          storeID: storeID
        )
        guard marker == previousMarker, self.selectedID == expectedDeviceID,
          self.bundleIdentifier == expectedBundleIdentifier.value
        else { throw SimulatorControlTargetError.changedTarget }

        let command = try SimulatorControlTarget.command(
          marker: marker,
          kind: kind,
          capturedState: capturedState
        )
        try mailbox.send(command: command)
        self.controlStatus = "Request sent to \(device.name); waiting for the debug app's receipt."

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
          guard !Task.isCancelled else { throw CancellationError() }
          guard try mailbox.readMarker() == marker else {
            throw SimulatorControlTargetError.changedTarget
          }
          if let receipt = try mailbox.readReceipt(),
            SimulatorControlTarget.matches(receipt, command: command)
          {
            let detail = receipt.message.map { " " + $0 } ?? ""
            switch receipt.status {
            case .applied:
              self.controlStatus =
                "\(kind.rawValue.capitalized) confirmed by \(marker.storeID) on \(device.name)."
                + detail
            case .rejected:
              self.controlStatus =
                "\(marker.storeID) on \(device.name) rejected the request." + detail
            }
            return
          }
          try await Task.sleep(for: .milliseconds(150))
        }
        self.controlStatus = "Receipt not confirmed for \(marker.storeID) on \(device.name)."
        throw SimulatorControlTargetError.timeout
      }
      await capture()
    }

    func refresh() async {
      await perform {
        try await self.loadDevices()
        self.status =
          self.devices.isEmpty ? "No available simulator devices." : "Simulator devices updated."
      }
    }

    private func loadDevices() async throws {
      devices = try await cli.devices()
      if !devices.contains(where: { $0.id == selectedID }) {
        selectedID = devices.first?.id
      }
    }

    func chooseApp() {
      let panel = NSOpenPanel()
      panel.title = "Choose a built simulator app"
      panel.message = "Select an app bundle from your simulator build products."
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.treatsFilePackagesAsDirectories = false
      panel.allowsMultipleSelection = false
      panel.allowedContentTypes = [.applicationBundle]
      guard panel.runModal() == .OK, let url = panel.url else { return }
      appURL = url
      if let identifier = Bundle(url: url)?.bundleIdentifier,
        SimulatorBundleIdentifier(identifier) != nil
      {
        bundleIdentifier = identifier
      }
    }

    func boot() async {
      guard let device, device.canBoot else { return }
      await perform {
        try await self.cli.boot(device.id)
        try await self.loadDevices()
        self.status = "Boot requested for \(device.name). Refresh if it is still starting."
      }
    }

    func openSimulator() async {
      await perform {
        try await self.cli.openSimulator()
        self.status = "Opened Simulator. The preview targets the selected device."
      }
    }

    func install() async {
      guard let device, device.isBooted, let appURL else { return }
      await perform {
        try await self.cli.install(device.id, app: appURL)
        self.status = "Installed \(appURL.lastPathComponent) on \(device.name)."
      }
    }

    func launch() async {
      guard let device, device.isBooted,
        let identifier = SimulatorBundleIdentifier(bundleIdentifier)
      else { return }
      await perform {
        try await self.cli.launch(device.id, bundleIdentifier: identifier)
        self.status = "Launched \(identifier.value) on \(device.name)."
      }
      await capture()
    }

    func capture() async {
      guard !isCapturing, !isBusy, let device, device.isBooted else { return }
      isCapturing = true
      defer { isCapturing = false }
      do {
        let data = try await cli.screenshot(device.id)
        guard selectedID == device.id, !Task.isCancelled else { return }
        guard let image = NSImage(data: data) else { throw SimulatorCLI.Failure.outputTooLarge }
        self.image = image
        previewTimestamp = .now
      } catch {
        guard selectedID == device.id, !Task.isCancelled else { return }
        self.error = "Preview unavailable. \(error.localizedDescription)"
        autoRefresh = false
      }
    }

    private func perform(_ operation: () async throws -> Void) async {
      guard !isBusy else { return }
      isBusy = true
      error = nil
      defer { isBusy = false }
      do { try await operation() } catch { self.error = error.localizedDescription }
    }
  }

  struct SimulatorPanel: View {
    let model: SimulatorPanelModel
    let snapshot: CapturedState?
    let selectedStoreID: String?
    @State private var pendingRestore: PendingRestore?

    private struct PendingRestore: Identifiable {
      let id = UUID()
      let snapshot: CapturedState
      let deviceID: UUID
      let deviceName: String
      let bundle: SimulatorBundleIdentifier
    }

    private var storeID: String? {
      guard let store = selectedStoreID, !store.isEmpty else { return nil }
      return store
    }

    private var canCheck: Bool {
      model.device?.isBooted == true && storeID != nil
        && SimulatorBundleIdentifier(model.bundleIdentifier) != nil && !model.isBusy
    }

    var body: some View {
      @Bindable var model = model
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
              Label("Simulator", systemImage: "iphone.and.arrow.right.inward")
                .font(.title2.bold())
              Text("Local developer controls")
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Simulator", systemImage: "arrow.up.forward.app") {
              Task { await model.openSimulator() }
            }
            .disabled(model.isBusy)
          }

          Label {
            Text(
              "Timeline playback is read-only. A matching, explicitly enabled simulator debug app can restore a selected captured state on request."
            )
          } icon: {
            Image(systemName: "info.circle")
          }
          .font(.callout)
          .foregroundStyle(.secondary)

          GroupBox("Device") {
            VStack(alignment: .leading, spacing: 12) {
              HStack {
                Picker("Simulator", selection: $model.selectedID) {
                  Text("Select a device").tag(UUID?.none)
                  ForEach(model.devices) { device in
                    Text("\(device.name) · \(device.runtimeName)")
                      .tag(Optional(device.id))
                  }
                }
                .disabled(model.isBusy)
                Button {
                  Task { await model.refresh() }
                } label: {
                  Image(systemName: "arrow.clockwise").accessibilityLabel("Refresh device list")
                }
                .disabled(model.isBusy)
              }
              if let device = model.device {
                HStack {
                  Label(device.state, systemImage: device.isBooted ? "circle.fill" : "circle")
                    .foregroundStyle(device.isBooted ? Color.green : Color.secondary)
                  Spacer()
                  Button("Boot") { Task { await model.boot() } }
                    .disabled(!device.canBoot || model.isBusy)
                }
                .font(.callout)
              } else {
                Text("Install Xcode and a simulator runtime, then refresh.")
                  .font(.callout).foregroundStyle(.secondary)
              }
            }
            .padding(6)
          }

          GroupBox("App") {
            VStack(alignment: .leading, spacing: 10) {
              HStack {
                Button("Choose .app…", systemImage: "folder") { model.chooseApp() }
                  .disabled(model.isBusy)
                Text(model.appURL?.lastPathComponent ?? "No app selected")
                  .lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button("Install") { Task { await model.install() } }
                  .disabled(model.appURL == nil || model.device?.isBooted != true || model.isBusy)
              }
              HStack {
                TextField("Bundle identifier", text: $model.bundleIdentifier)
                  .textFieldStyle(.roundedBorder)
                  .disabled(model.isBusy)
                Button("Launch", systemImage: "play.fill") { Task { await model.launch() } }
                  .disabled(!model.canLaunch || model.isBusy)
              }
            }
            .padding(6)
          }

          GroupBox("Debug state control") {
            VStack(alignment: .leading, spacing: 10) {
              Text(
                storeID.map { "Selected store: " + $0 } ?? "Select a timeline event with a store."
              )
              .font(.callout)
              HStack {
                Button("Check Connection", systemImage: "link") {
                  guard let storeID else { return }
                  Task { await model.checkConnection(storeID: storeID) }
                }
                .disabled(!canCheck)
                Spacer()
                if model.connectionMatches(storeID: storeID) {
                  Label("Matched", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.caption)
                } else {
                  Label("Not connected", systemImage: "link.badge.plus")
                    .foregroundStyle(.secondary).font(.caption)
                }
              }
              if let snapshot {
                Text("Captured state #\(snapshot.event.sequence) · \(snapshot.payload.typeName)")
                  .font(.caption).foregroundStyle(.secondary).lineLimit(2)
              }
              HStack {
                Button("Pause app") { send(.pause) }
                Button("Resume app") { send(.resume) }
                Spacer()
                Button("Restore captured state…", systemImage: "arrow.uturn.backward.circle") {
                  guard let snapshot, let device = model.device,
                    let bundle = SimulatorBundleIdentifier(model.bundleIdentifier)
                  else { return }
                  pendingRestore = PendingRestore(
                    snapshot: snapshot,
                    deviceID: device.id,
                    deviceName: device.name,
                    bundle: bundle
                  )
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                  snapshot?.payload.privacy != .sensitive || snapshot?.event.storeID != storeID
                    || !model.connectionMatches(storeID: storeID) || model.isBusy
                )
              }
              .disabled(!model.connectionMatches(storeID: storeID) || model.isBusy)
              if let status = model.controlStatus {
                Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
              }
              Text(
                "Only a matching debug app in this selected simulator is eligible. Restore sends one typed snapshot, not an action or effect; the app decides whether to apply it."
              )
              .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
          }

          HStack {
            Text("Device preview").font(.headline)
            Spacer()
            Toggle("Auto-refresh", isOn: $model.autoRefresh)
              .toggleStyle(.switch)
              .disabled(model.device?.isBooted != true)
            Button {
              Task { await model.capture() }
            } label: {
              Image(systemName: "camera").accessibilityLabel("Refresh screenshot")
            }
            .disabled(model.device?.isBooted != true || model.isBusy || model.isCapturing)
          }
          ZStack {
            RoundedRectangle(cornerRadius: 16).fill(Color(nsColor: .controlBackgroundColor))
            if let image = model.image {
              Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .padding(12)
                .accessibilityLabel("Current screenshot of selected simulator")
            } else {
              VStack(spacing: 10) {
                Image(systemName: "iphone.gen3").font(.system(size: 44, weight: .light))
                Text("No device preview").font(.headline)
                Text("Boot a simulator and refresh its screenshot.")
                  .font(.callout)
                  .multilineTextAlignment(.center)
              }
              .foregroundStyle(.secondary)
              .padding()
            }
            if model.isCapturing {
              ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(12)
            }
          }
          .frame(minHeight: 260, idealHeight: 420, maxHeight: 560)

          if let timestamp = model.previewTimestamp {
            Text("Local screenshot · \(timestamp.formatted(date: .omitted, time: .standard))")
              .font(.caption).foregroundStyle(.secondary)
          }
          if model.isBusy { ProgressView("Running local simulator command…") }
          if let error = model.error {
            Label(error, systemImage: "exclamationmark.triangle")
              .font(.callout).foregroundStyle(.orange)
              .textSelection(.enabled)
          } else if let status = model.status {
            Label(status, systemImage: "checkmark.circle")
              .font(.callout).foregroundStyle(.secondary)
          }
          Text(
            "Preview uses local simctl screenshots and never transmits the image. No Screen Recording permission or desktop capture is needed."
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        .padding(22)
      }
      .task {
        if model.devices.isEmpty { await model.refresh() }
      }
      .task(id: model.autoRefresh ? model.selectedID : nil) {
        guard model.autoRefresh else { return }
        while !Task.isCancelled, model.autoRefresh {
          await model.capture()
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
      }
      .onDisappear { model.autoRefresh = false }
      .confirmationDialog(
        "Restore captured state to simulator?",
        isPresented: Binding(
          get: { pendingRestore != nil },
          set: { if !$0 { pendingRestore = nil } }
        ),
        titleVisibility: .visible,
        presenting: pendingRestore
      ) { request in
        Button("Restore state #\(request.snapshot.event.sequence)") {
          pendingRestore = nil
          Task {
            await model.control(
              kind: .restore,
              storeID: request.snapshot.event.storeID,
              capturedState: request.snapshot,
              expectedDeviceID: request.deviceID,
              expectedBundleIdentifier: request.bundle
            )
          }
        }
        Button("Cancel", role: .cancel) { pendingRestore = nil }
      } message: { request in
        Text(
          "Send capture #\(request.snapshot.event.sequence) for store \(request.snapshot.event.storeID) to \(request.bundle.value) on \(request.deviceName). This can replace that debug app's in-memory state. The imported session and other simulators are unchanged."
        )
      }
    }

    private func send(_ kind: DiagnosticSimulatorCommand.Kind) {
      guard let storeID, let device = model.device,
        let bundle = SimulatorBundleIdentifier(model.bundleIdentifier)
      else { return }
      Task {
        await model.control(
          kind: kind,
          storeID: storeID,
          expectedDeviceID: device.id,
          expectedBundleIdentifier: bundle
        )
      }
    }
  }
#endif

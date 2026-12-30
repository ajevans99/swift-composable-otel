#if os(macOS)
  import AppKit
  import ComposableDiagnostics
  import SwiftUI
  import UniformTypeIdentifiers

  @main
  struct ComposableInspectorApp: App {
    var body: some Scene {
      WindowGroup("Composable Inspector") {
        InspectorView()
          .frame(minWidth: 940, minHeight: 620)
      }
      .defaultSize(width: 1320, height: 820)
    }
  }

  private struct InspectorView: View {
    @State private var model = InspectorModel()
    @State private var simulatorModel = SimulatorPanelModel()
    @State private var isImporting = false
    @State private var detailTab: DetailTab = .event
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    private enum DetailTab: String, CaseIterable {
      case event = "Event"
      case simulator = "Simulator"
    }

    var body: some View {
      @Bindable var model = model
      NavigationSplitView(columnVisibility: $columnVisibility) {
        sessionSidebar
          .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 300)
      } content: {
        timelineColumn
          .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 500)
      } detail: {
        VStack(spacing: 0) {
          HStack {
            Picker("Details", selection: $detailTab) {
              ForEach(DetailTab.allCases, id: \.self) { tab in
                Text(tab.rawValue).tag(tab)
              }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 245)
            Spacer()
            Label("Local only", systemImage: "lock")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 18)
          .padding(.vertical, 10)
          Divider()
          if detailTab == .event {
            eventDetail
          } else {
            SimulatorPanel(
              model: simulatorModel,
              snapshot: model.capturedState,
              selectedStoreID: model.selectedEvent?.storeID
            )
          }
        }
      }
      .navigationTitle(model.fileName.isEmpty ? "Composable Inspector" : model.fileName)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Open Session", systemImage: "folder") { isImporting = true }
            .keyboardShortcut("o", modifiers: [.command])
            .disabled(model.isLoading)
        }
      }
      .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, .data]) { result in
        switch result {
        case let .success(url): Task { await model.open(url) }
        case let .failure(error): model.showOpenFailure(error)
        }
      }
      .alert(
        "Unable to open session",
        isPresented: Binding(
          get: { model.errorMessage != nil },
          set: { if !$0 { model.dismissError() } }
        )
      ) {
        Button("OK") { model.dismissError() }
      } message: {
        Text(model.errorMessage ?? "")
      }
    }

    private var sessionSidebar: some View {
      @Bindable var model = model
      return ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
              .font(.system(size: 28, weight: .medium))
              .foregroundStyle(Color.accentColor)
              .accessibilityHidden(true)
            Text("Composable").font(.title2.bold())
            Text("Inspector")
              .font(.title3.weight(.medium))
              .foregroundStyle(.secondary)
          }

          if let timeline = model.timeline {
            VStack(alignment: .leading, spacing: 10) {
              Text("SESSION").font(.caption.bold()).foregroundStyle(.secondary)
              Text(model.fileName).font(.headline).lineLimit(3)
              Text(timeline.session.sessionID.uuidString)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
              StatTile(value: timeline.events.count.formatted(), label: "Recorded entries")
              StatTile(value: String(timeline.stores.count), label: "Stores")
              Label(
                timeline.session.hasGaps ? "Timeline gaps" : "No known sequence gaps",
                systemImage: timeline.session.hasGaps
                  ? "exclamationmark.triangle" : "checkmark.circle"
              )
              .font(.caption)
              .foregroundStyle(timeline.session.hasGaps ? Color.orange : Color.secondary)
              if timeline.session.hasPayloadOmissions {
                Label("Payloads omitted", systemImage: "eye.slash")
                  .font(.caption).foregroundStyle(.orange)
              }
              Text("Capture: \(timeline.session.capturePolicy.rawValue)")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
              Text("FILTERS").font(.caption.bold()).foregroundStyle(.secondary)
              Picker("Store", selection: $model.filter.store) {
                Text("All stores").tag(String?.none)
                ForEach(timeline.stores, id: \.self) { store in Text(store).tag(Optional(store)) }
              }
              Picker("Kind", selection: $model.filter.kind) {
                Text("All kinds").tag(String?.none)
                ForEach(timeline.kinds, id: \.self) { kind in
                  Text(InspectorFormatting.title(kind)).tag(Optional(kind))
                }
              }
              Button("Clear Filters") { model.filter = TimelineFilter() }
                .buttonStyle(.link)
                .disabled(model.filter == TimelineFilter())
            }
          } else {
            Text(
              "Open a diagnostic session to inspect its actions, captured state, effects, and dependencies."
            )
            .font(.callout).foregroundStyle(.secondary)
            Button("Open Session…", systemImage: "folder") { isImporting = true }
              .controlSize(.large)
            if model.isLoading { ProgressView() }
          }

          Spacer(minLength: 0)
          Divider()
          Label("On-device archive", systemImage: "lock.shield")
            .font(.caption.weight(.medium))
          Text(
            "Session contents stay local. Timeline playback never executes recorded actions or effects."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color(nsColor: .windowBackgroundColor))
    }

    private var timelineColumn: some View {
      @Bindable var model = model
      return VStack(spacing: 0) {
        if let timeline = model.timeline, !timeline.events.isEmpty {
          HStack {
            Text("Timeline").font(.title3.bold())
            Spacer()
            Text("\(model.events.count) / \(timeline.events.count)")
              .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
          .padding(.horizontal, 15)
          .padding(.top, 14)
          TextField("Search events, stores, or IDs", text: $model.filter.query)
            .textFieldStyle(.roundedBorder)
            .padding(14)

          if model.events.isEmpty {
            ContentUnavailableView.search(
              text: model.filter.query.isEmpty ? "Current filters" : model.filter.query
            )
          } else {
            ScrollViewReader { proxy in
              List(
                selection: Binding(
                  get: { model.selectedSequence },
                  set: { model.select(sequence: $0) }
                )
              ) {
                ForEach(model.events) { event in
                  TimelineRow(event: event)
                    .tag(event.sequence)
                    .id(event.sequence)
                }
              }
              .listStyle(.inset(alternatesRowBackgrounds: true))
              .onChange(of: model.selectedSequence) { _, sequence in
                guard let sequence, model.events.contains(where: { $0.sequence == sequence }) else {
                  return
                }
                proxy.scrollTo(sequence, anchor: .center)
              }
            }
          }
          if let selected = model.selectedEvent,
            !model.events.contains(where: { $0.sequence == selected.sequence })
          {
            Text("The current cursor is hidden by the filters.")
              .font(.caption).foregroundStyle(.secondary)
              .padding(6)
          }
          Divider()
          timelineControls(timeline)
        } else {
          ContentUnavailableView {
            Label(
              model.timeline == nil ? "No session open" : "Empty session",
              systemImage: "waveform.path"
            )
          } description: {
            Text(
              model.timeline == nil
                ? "Choose an archive exported by Composable Diagnostics."
                : "This archive has no retained events."
            )
          } actions: {
            Button("Open Session…") { isImporting = true }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }

    private func timelineControls(_ timeline: InspectorTimeline) -> some View {
      VStack(spacing: 10) {
        Slider(
          value: Binding(
            get: { Double(model.selectedIndex ?? 0) },
            set: { model.select(index: Int($0.rounded())) }
          ),
          in: 0...Double(max(1, timeline.events.count - 1)),
          step: 1
        )
        .accessibilityLabel("Recorded event cursor")
        .disabled(timeline.events.count < 2)

        HStack {
          Text("ENTRY \((model.selectedIndex ?? 0) + 1) / \(timeline.events.count)")
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(.secondary)
          Spacer()
          if let selected = model.selectedEvent {
            Text(InspectorFormatting.timestamp(selected.offsetNanoseconds))
              .font(.caption.monospacedDigit())
          }
        }

        HStack(spacing: 8) {
          Button {
            model.checkpoint(forward: false)
          } label: {
            Image(systemName: "backward.end.alt.fill")
          }
          .help("Previous captured state")
          .accessibilityLabel("Previous captured state")
          .disabled(model.previousCheckpoint == nil)
          Button {
            model.step(forward: false)
          } label: {
            Image(systemName: "backward.fill")
          }
          .help("Previous event").accessibilityLabel("Previous event").disabled(!model.hasPrevious)

          Button {
            model.togglePlayback()
          } label: {
            Label(
              model.isPlaying ? "Pause" : "Play timeline",
              systemImage: model.isPlaying ? "pause.fill" : "play.fill"
            )
          }
          .buttonStyle(.borderedProminent)
          .disabled(timeline.events.count < 2)

          Button {
            model.step(forward: true)
          } label: {
            Image(systemName: "forward.fill")
          }
          .help("Next event").accessibilityLabel("Next event").disabled(!model.hasNext)
          Button {
            model.checkpoint(forward: true)
          } label: {
            Image(systemName: "forward.end.alt.fill")
          }
          .help("Next captured state")
          .accessibilityLabel("Next captured state")
          .disabled(model.nextCheckpoint == nil)
        }
        Text("Recorded timeline · no live action injection")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      .padding(14)
      .background(.bar)
    }

    @ViewBuilder private var eventDetail: some View {
      if let event = model.selectedEvent {
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 9) {
              HStack {
                EventBadge(kind: event.kind)
                Spacer()
                Text("#\(event.sequence)")
                  .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
              }
              Text(event.name.isEmpty ? InspectorFormatting.title(event.kind) : event.name)
                .font(.title2.bold())
                .textSelection(.enabled)
              Text(event.storeID.isEmpty ? "Session-wide" : event.storeID)
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            GroupBox("Event metadata") {
              VStack(alignment: .leading, spacing: 8) {
                MetadataLine(
                  label: "Offset",
                  value: InspectorFormatting.timestamp(event.offsetNanoseconds)
                )
                MetadataLine(label: "Kind", value: event.kind.rawValue)
                if let correlationID = event.correlationID {
                  MetadataLine(label: "Correlation", value: correlationID.uuidString)
                }
                if let parentID = event.parentID {
                  MetadataLine(label: "Parent", value: parentID.uuidString)
                }
              }
              .padding(6)
            }

            if let gap = event.gap {
              Label(
                "Missing sequences \(gap.firstSequence)–\(gap.lastSequence)",
                systemImage: "exclamationmark.triangle"
              )
              .font(.headline)
              .foregroundStyle(.orange)
              Text(
                "Some events were not retained. The inspector cannot reconstruct state through this gap."
              )
              .font(.callout).foregroundStyle(.secondary)
            } else {
              if !event.omittedPayloadKeys.isEmpty {
                GroupBox("Omitted payloads") {
                  VStack(alignment: .leading, spacing: 6) {
                    ForEach(event.omittedPayloadKeys, id: \.self) { key in
                      Label(key, systemImage: "eye.slash").font(.callout)
                    }
                    Text(
                      "These payloads were not retained or exported; their values cannot be recovered."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                  }
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(6)
                }
              }

              if let before = event.payloads["before"], let after = event.payloads["after"],
                event.kind == .stateTransition
              {
                Text("Captured state transition").font(.headline)
                HStack(alignment: .top, spacing: 12) {
                  PayloadCard(name: "Before", payload: before)
                  PayloadCard(name: "After", payload: after)
                }
              }
              ForEach(event.payloads.keys.sorted(), id: \.self) { key in
                if let payload = event.payloads[key],
                  !(event.kind == .stateTransition && event.payloads["before"] != nil
                    && event.payloads["after"] != nil && (key == "before" || key == "after"))
                {
                  PayloadCard(name: key, payload: payload)
                }
              }
              if event.payloads.isEmpty && event.omittedPayloadKeys.isEmpty {
                Text("No payload was captured for this event.")
                  .font(.callout).foregroundStyle(.secondary)
              }

              Divider()
              Text("State at cursor").font(.headline)
              if let state = model.capturedState {
                Text(
                  "Latest recorded state from event #\(state.event.sequence). This is a capture, not recomputed application state."
                )
                .font(.caption).foregroundStyle(.secondary)
                if state.event.sequence != event.sequence {
                  PayloadCard(name: "State snapshot", payload: state.payload)
                }
              } else {
                Label("No reliable captured state available", systemImage: "questionmark.circle")
                  .font(.callout).foregroundStyle(.secondary)
                Text("A checkpoint may be missing, omitted, or separated by a timeline gap.")
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
          }
          .padding(22)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        ContentUnavailableView(
          "No event selected",
          systemImage: "sidebar.right",
          description: Text("Select a timeline entry to inspect its metadata and JSON payloads.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  private struct StatTile: View {
    let value: String
    let label: String
    var body: some View {
      VStack(alignment: .leading, spacing: 2) {
        Text(value).font(.system(.title2, design: .rounded).weight(.semibold)).monospacedDigit()
        Text(label).font(.caption).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    }
  }

  private struct TimelineRow: View {
    let event: DiagnosticEvent
    var body: some View {
      HStack(alignment: .top, spacing: 9) {
        Image(systemName: event.kind.symbol)
          .foregroundStyle(event.kind.tint)
          .frame(width: 18, height: 22)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(event.name.isEmpty ? InspectorFormatting.title(event.kind) : event.name)
              .font(.system(.callout, weight: .medium))
              .lineLimit(2)
            Spacer()
            Text("#\(event.sequence)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
          }
          HStack(spacing: 6) {
            Text(InspectorFormatting.title(event.kind)).font(.caption2)
              .foregroundStyle(event.kind.tint)
            if !event.storeID.isEmpty {
              Text(event.storeID).font(.caption2).lineLimit(1)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(InspectorFormatting.timestamp(event.offsetNanoseconds))
              .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
          }
        }
      }
      .padding(.vertical, 4)
    }
  }

  private struct EventBadge: View {
    let kind: DiagnosticEventKind
    var body: some View {
      Label(InspectorFormatting.title(kind), systemImage: kind.symbol)
        .font(.caption.weight(.medium))
        .foregroundStyle(kind.tint)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(kind.tint.opacity(0.12), in: Capsule())
    }
  }

  extension DiagnosticEventKind {
    fileprivate var symbol: String {
      switch self {
      case .checkpoint: "flag.checkered"
      case .action: "arrow.right.circle"
      case .stateTransition: "arrow.triangle.branch"
      case .effectStarted, .effectOutput, .effectCompleted: "bolt"
      case .effectCancelled, .dependencyCancelled: "stop.circle"
      case .dependencyStarted, .dependencyResult: "shippingbox"
      case .effectFailed, .dependencyFailed, .gap: "exclamationmark.triangle"
      case .note: "note.text"
      }
    }

    fileprivate var tint: Color {
      switch self {
      case .checkpoint: .mint
      case .action: .blue
      case .stateTransition: .purple
      case .effectStarted, .effectOutput, .effectCompleted: .teal
      case .dependencyStarted, .dependencyResult: .indigo
      case .effectFailed, .dependencyFailed: .red
      case .effectCancelled, .dependencyCancelled, .gap: .orange
      case .note: .secondary
      }
    }
  }

  private struct MetadataLine: View {
    let label: String
    let value: String
    var body: some View {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(label).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
        Text(value).font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
        Spacer(minLength: 0)
      }
      .font(.callout)
    }
  }

  private struct PayloadCard: View {
    let name: String
    let payload: DiagnosticPayload

    var body: some View {
      GroupBox {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text(name).font(.headline)
            Spacer(minLength: 4)
            if payload.privacy == .sensitive {
              Label("Sensitive", systemImage: "lock.fill")
                .foregroundStyle(.orange)
                .font(.caption2)
            }
            Button {
              if let text = String(data: payload.data, encoding: .utf8) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
              }
            } label: {
              Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy raw JSON to clipboard")
            .accessibilityLabel("Copy raw \(name) JSON")
          }
          Text(payload.typeName)
            .font(.caption2.monospaced()).foregroundStyle(.secondary)
            .textSelection(.enabled)
          Text("\(payload.data.count.formatted()) bytes · \(payload.privacy.rawValue)")
            .font(.caption2).foregroundStyle(.secondary)
          ScrollView([.horizontal, .vertical]) {
            Text(InspectorFormatting.json(payload.data))
              .font(.system(.caption, design: .monospaced))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(10)
          }
          .frame(minHeight: 70, maxHeight: 280)
          .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(4)
      }
    }
  }
#else
  @main
  enum ComposableInspectorApp {
    static func main() {
      print("Composable Inspector requires macOS 15 or later and Xcode for simulator controls.")
    }
  }
#endif

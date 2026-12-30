#if os(macOS)
  import ComposableDiagnostics
  import Foundation
  import Observation

  @MainActor
  @Observable
  final class InspectorModel {
    private(set) var timeline: InspectorTimeline?
    private(set) var fileName = ""
    var filter = TimelineFilter()
    private(set) var selectedSequence: UInt64?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0

    var events: [DiagnosticEvent] { timeline?.filtered(filter) ?? [] }
    var selectedEvent: DiagnosticEvent? { timeline?.event(sequence: selectedSequence) }
    var selectedIndex: Int? { timeline?.index(of: selectedSequence) }
    var capturedState: CapturedState? { timeline?.capturedState(at: selectedSequence) }
    var hasPrevious: Bool { (selectedIndex ?? 0) > 0 }
    var hasNext: Bool { (selectedIndex ?? -1) + 1 < (timeline?.events.count ?? 0) }
    var previousCheckpoint: DiagnosticEvent? {
      timeline?.checkpoint(from: selectedSequence, forward: false)
    }
    var nextCheckpoint: DiagnosticEvent? {
      timeline?.checkpoint(from: selectedSequence, forward: true)
    }

    func open(_ url: URL) async {
      pause()
      loadGeneration &+= 1
      let generation = loadGeneration
      isLoading = true
      errorMessage = nil
      do {
        let session = try await Task.detached(priority: .userInitiated) {
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
          // Apply the archive's size bound before allocation as well as during decoding.
          guard size <= DiagnosticArchiveLimits().maxBytes else { throw OpenFailure.tooLarge }
          return try DiagnosticArchive.decode(Data(contentsOf: url, options: .mappedIfSafe))
        }.value
        guard generation == loadGeneration else { return }
        let timeline = InspectorTimeline(session: session)
        self.timeline = timeline
        fileName = url.lastPathComponent
        filter = TimelineFilter()
        selectedSequence = timeline.events.first?.sequence
      } catch {
        guard generation == loadGeneration else { return }
        errorMessage = "Could not open \(url.lastPathComponent). \(error.localizedDescription)"
      }
      if generation == loadGeneration { isLoading = false }
    }

    private enum OpenFailure: LocalizedError {
      case tooLarge
      var errorDescription: String? { "Session file exceeds the 16 MB inspector import limit." }
    }

    func showOpenFailure(_ error: Error) {
      errorMessage = error.localizedDescription
    }

    func dismissError() { errorMessage = nil }

    func select(sequence: UInt64?) {
      pause()
      selectedSequence = sequence
    }

    func select(index: Int) {
      select(sequence: timeline?.event(at: index)?.sequence)
    }

    func step(forward: Bool) {
      guard let index = selectedIndex else { return }
      let target = index + (forward ? 1 : -1)
      guard let event = timeline?.event(at: target) else { return }
      select(sequence: event.sequence)
    }

    func checkpoint(forward: Bool) {
      guard let event = timeline?.checkpoint(from: selectedSequence, forward: forward) else {
        return
      }
      select(sequence: event.sequence)
    }

    func togglePlayback() {
      if isPlaying {
        pause()
        return
      }
      guard let timeline, !timeline.events.isEmpty else { return }
      if !hasNext { selectedSequence = timeline.events.first?.sequence }
      guard hasNext else { return }
      isPlaying = true
      playbackTask = Task { [weak self] in
        while !Task.isCancelled {
          guard let index = self?.selectedIndex,
            let delay = self?.timeline?.nextDelay(after: index)
          else { break }
          do { try await Task.sleep(for: delay) } catch { break }
          guard !Task.isCancelled,
            let next = self?.timeline?.event(at: index + 1)
          else { break }
          self?.selectedSequence = next.sequence
        }
        guard !Task.isCancelled else { return }
        self?.isPlaying = false
        self?.playbackTask = nil
      }
    }

    func pause() {
      playbackTask?.cancel()
      playbackTask = nil
      isPlaying = false
    }
  }
#endif

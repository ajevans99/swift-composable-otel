import ComposableDiagnostics
import ComposableDiagnosticsTCA
import ComposableReplay
import Foundation
import Testing

struct DiagnosticDependencyTests {
  private actor LiveProbe {
    var calls = 0
    func run() -> String {
      calls += 1
      return "live result"
    }
  }

  private struct MockProvider: DiagnosticDependencyReplayProvider {
    var reject = false

    func response(storeID: String, name: String, input: DiagnosticPayload) async throws
      -> DiagnosticPayload
    {
      guard !reject, storeID == "test", name == "fetch", try input.decode(Int.self) == 42 else {
        throw MockFailure.mismatch
      }
      return try DiagnosticPayload.encode("recorded result")
    }
  }

  private enum MockFailure: Error { case mismatch }

  @Test func replayBypassesLiveClosure() async throws {
    let probe = LiveProbe()
    let output: String = try await DiagnosticDependency.withReplay(
      storeID: "test",
      provider: MockProvider()
    ) {
      try await DiagnosticDependency.call(name: "fetch", input: 42) {
        await probe.run()
      }
    }
    #expect(output == "recorded result")
    #expect(await probe.calls == 0)
  }

  @Test func rejectedReplayNeverFallsThrough() async throws {
    let probe = LiveProbe()
    await #expect(throws: MockFailure.self) {
      let _: String = try await DiagnosticDependency.withReplay(
        storeID: "test",
        provider: MockProvider(reject: true)
      ) {
        try await DiagnosticDependency.call(name: "fetch", input: 42) {
          await probe.run()
        }
      }
    }
    #expect(await probe.calls == 0)
  }

  @Test func ordinaryDependencyWithoutReplayRunsLive() async throws {
    let probe = LiveProbe()
    let output: String = try await DiagnosticDependency.call(name: "fetch", input: 42) {
      await probe.run()
    }
    #expect(output == "live result")
    #expect(await probe.calls == 1)
  }

  @Test func actualTranscriptProviderConsumesRecordedResponse() async throws {
    let recorder = DiagnosticRecorder(configuration: .init(capturePolicy: .localSensitivePayloads))
    let id = UUID()
    _ = recorder.record(
      kind: .dependencyStarted,
      storeID: "test",
      name: "fetch",
      correlationID: id,
      payloads: ["input": try DiagnosticPayload.encode(42)]
    )
    _ = recorder.record(
      kind: .dependencyResult,
      storeID: "test",
      name: "fetch",
      correlationID: id,
      payloads: ["output": try DiagnosticPayload.encode("recorded result")]
    )
    let timeline = try ReplayTimeline(recorder.snapshot())
    let provider = try DiagnosticTranscriptProvider(
      transcript: DependencyTranscript(timeline: timeline)
    )
    let probe = LiveProbe()
    let output: String = try await DiagnosticDependency.withReplay(
      storeID: "test",
      provider: provider
    ) {
      try await DiagnosticDependency.call(name: "fetch", input: 42) { await probe.run() }
    }
    #expect(output == "recorded result")
    #expect(await probe.calls == 0)
    try await provider.finish()
  }
}

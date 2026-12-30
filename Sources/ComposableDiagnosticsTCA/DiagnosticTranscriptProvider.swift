import ComposableDiagnostics
import ComposableReplay

/// Sequential typed dependency replay. The actor serializes transcript
/// consumption and the cursor latches mismatches; no live closure is retained.
public actor DiagnosticTranscriptProvider: DiagnosticDependencyReplayProvider {
  private var cursor: DependencyReplayCursor

  public init(transcript: DependencyTranscript) {
    cursor = transcript.makeCursor()
  }

  public func response(
    storeID: String,
    name: String,
    input: DiagnosticPayload
  ) async throws -> DiagnosticPayload {
    try cursor.response(storeID: storeID, name: name, input: input)
  }

  public func finish() throws {
    try cursor.finish()
  }
}

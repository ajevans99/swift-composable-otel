import ComposableDiagnostics
import Foundation

enum SimulatorControlTargetError: LocalizedError, Sendable {
  case invalidContainer
  case unsupportedApp
  case targetMismatch
  case snapshotNotRestorable
  case changedTarget
  case timeout

  var errorDescription: String? {
    switch self {
    case .invalidContainer: return "Could not verify the selected app's simulator data container."
    case .unsupportedApp:
      return
        "The running app has no enabled debug/simulator control marker. Launch a supported debug build."
    case .targetMismatch:
      return
        "The simulator marker's bundle or store does not match the selected session. Nothing was sent."
    case .snapshotNotRestorable:
      return "Select a full local state capture. Projections and omitted state cannot be restored."
    case .changedTarget:
      return
        "The selected simulator, bundle, store, or debug session changed. Check the connection again."
    case .timeout:
      return
        "No matching receipt arrived. The command may still be pending; inspect the local app before retrying."
    }
  }
}

/// The imported archive supplies data, never a filesystem destination. All
/// command destinations derive from a successful local simctl container lookup.
enum SimulatorControlTarget {
  static func mailbox(in dataContainer: URL) throws -> DiagnosticSimulatorMailbox {
    guard dataContainer.isFileURL, dataContainer.path.hasPrefix("/"), dataContainer.path != "/"
    else {
      throw SimulatorControlTargetError.invalidContainer
    }
    let root = dataContainer.standardizedFileURL.resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { throw SimulatorControlTargetError.invalidContainer }

    let documents = root.appendingPathComponent("Documents", isDirectory: true)
    let directory = documents.appendingPathComponent(
      DiagnosticSimulatorMailbox.directoryName,
      isDirectory: true
    )
    // Resolve existing ancestors explicitly: resolving the complete URL may not
    // inspect an ancestor symlink when its last path component does not exist.
    // destinationOfSymbolicLink also detects a dangling link.
    for url in [documents, directory] {
      guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil
      else { throw SimulatorControlTargetError.invalidContainer }
    }
    guard
      directory.resolvingSymlinksInPath().standardizedFileURL.path
        == directory.standardizedFileURL.path
    else { throw SimulatorControlTargetError.invalidContainer }
    return DiagnosticSimulatorMailbox(directory: directory)
  }

  static func verify(
    mailbox: DiagnosticSimulatorMailbox,
    bundle: SimulatorBundleIdentifier,
    storeID: String
  ) throws -> DiagnosticSimulatorMarker {
    guard let marker = try mailbox.readMarker() else {
      throw SimulatorControlTargetError.unsupportedApp
    }
    guard !storeID.isEmpty, marker.storeID == storeID, marker.bundleID == bundle.value else {
      throw SimulatorControlTargetError.targetMismatch
    }
    return marker
  }

  static func command(
    marker: DiagnosticSimulatorMarker,
    kind: DiagnosticSimulatorCommand.Kind,
    capturedState: CapturedState?
  ) throws -> DiagnosticSimulatorCommand {
    if kind == .restore {
      guard let capturedState, InspectorTimeline.isStateCapture(capturedState.event),
        capturedState.payload.privacy == .sensitive, capturedState.event.storeID == marker.storeID,
        capturedState.payload
          == (capturedState.event.kind == .checkpoint
            ? capturedState.event.payloads["state"] : capturedState.event.payloads["after"])
      else { throw SimulatorControlTargetError.snapshotNotRestorable }
      return DiagnosticSimulatorCommand(marker: marker, kind: kind, snapshot: capturedState.payload)
    }
    return DiagnosticSimulatorCommand(marker: marker, kind: kind)
  }

  static func matches(_ receipt: DiagnosticSimulatorReceipt, command: DiagnosticSimulatorCommand)
    -> Bool
  {
    receipt.commandID == command.id && receipt.nonce == command.nonce
      && receipt.version == command.version
  }
}

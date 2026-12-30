import Foundation

/// Filesystem-only, explicit simulator debugging protocol. The running debug app
/// creates the marker; the inspector must not manufacture one. This does not
/// connect to a physical device, open a socket, or grant production control.
public struct DiagnosticSimulatorMarker: Codable, Sendable, Equatable {
  public let version: Int
  public let nonce: UUID
  public let storeID: String
  public let bundleID: String
}

public struct DiagnosticSimulatorCommand: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable {
    case pause
    case restore
    case resume
  }

  public let version: Int
  public let id: UUID
  public let nonce: UUID
  public let storeID: String
  public let kind: Kind
  public let snapshot: DiagnosticPayload?

  public init(
    marker: DiagnosticSimulatorMarker,
    kind: Kind,
    snapshot: DiagnosticPayload? = nil
  ) {
    version = marker.version
    id = UUID()
    nonce = marker.nonce
    storeID = marker.storeID
    self.kind = kind
    self.snapshot = snapshot
  }
}

public struct DiagnosticSimulatorReceipt: Codable, Sendable, Equatable {
  public enum Status: String, Codable, Sendable {
    case applied
    case rejected
  }

  public let version: Int
  public let commandID: UUID
  public let nonce: UUID
  public let status: Status
  public let message: String?
}

public enum DiagnosticSimulatorMailboxError: Error, Equatable {
  case unavailable
  case invalidMarker
  case invalidCommand
  case busy
  case oversized
  case symbolicLink
}

/// One inspector writer and one debug-app consumer. The directory should be
/// supplied only from the verified data container of an explicitly chosen
/// simulator/bundle pair, never from an imported session. Requests are published
/// atomically, consumed once, and protected from stale sessions by a fresh nonce.
public struct DiagnosticSimulatorMailbox: Sendable {
  public static let directoryName = "ComposableDiagnosticsControl"
  private static let version = 1
  private static let maxFileBytes = 256 * 1024
  private static let maxSnapshotBytes = 128 * 1024

  public let directory: URL

  public init(directory: URL) {
    self.directory = directory
  }

  private var markerURL: URL { directory.appendingPathComponent("marker.json") }
  private var commandURL: URL { directory.appendingPathComponent("command.json") }
  private var receiptURL: URL { directory.appendingPathComponent("receipt.json") }

  /// Call only from a deliberately enabled DEBUG build on a simulator.
  /// A new marker invalidates any leftover request/receipt from an old process.
  @discardableResult
  public func start(storeID: String, bundleID: String) throws -> DiagnosticSimulatorMarker {
    guard Self.validIdentifier(storeID), Self.validIdentifier(bundleID) else {
      throw DiagnosticSimulatorMailboxError.invalidMarker
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Self.rejectLink(directory)
    try removeIfPresent(commandURL)
    try removeIfPresent(receiptURL)
    let marker = DiagnosticSimulatorMarker(
      version: Self.version,
      nonce: UUID(),
      storeID: storeID,
      bundleID: bundleID
    )
    try write(marker, to: markerURL)
    return marker
  }

  public func stop(marker: DiagnosticSimulatorMarker) throws {
    guard try readMarker() == marker else { return }
    try removeIfPresent(markerURL)
    try removeIfPresent(commandURL)
    try removeIfPresent(receiptURL)
  }

  /// Never creates a directory or marker.
  public func readMarker() throws -> DiagnosticSimulatorMarker? {
    guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
    try Self.rejectLink(directory)
    guard let marker: DiagnosticSimulatorMarker = try read(markerURL) else { return nil }
    guard marker.version == Self.version,
      Self.validIdentifier(marker.storeID), Self.validIdentifier(marker.bundleID)
    else { throw DiagnosticSimulatorMailboxError.invalidMarker }
    return marker
  }

  /// The inspector checks the selected simulator/bundle/store before calling.
  /// A hard-link publish of a complete temporary file fails rather than
  /// overwriting an unconsumed request, even when two writers race.
  public func send(command: DiagnosticSimulatorCommand) throws {
    guard let marker = try readMarker() else {
      throw DiagnosticSimulatorMailboxError.unavailable
    }
    try Self.validate(command, marker: marker)
    guard !FileManager.default.fileExists(atPath: commandURL.path) else {
      throw DiagnosticSimulatorMailboxError.busy
    }
    let temporary = directory.appendingPathComponent(".request-\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try write(command, to: temporary)
    do {
      try FileManager.default.linkItem(at: temporary, to: commandURL)
    } catch {
      if FileManager.default.fileExists(atPath: commandURL.path) {
        throw DiagnosticSimulatorMailboxError.busy
      }
      throw error
    }
  }

  /// Read and consume a matching command exactly once. The debug app should
  /// reject invalid payload types and issue an explicit receipt, not restore
  /// arbitrary state or allow a recording to execute side effects.
  public func nextCommand(
    marker: DiagnosticSimulatorMarker
  ) throws -> DiagnosticSimulatorCommand? {
    guard try readMarker() == marker else {
      throw DiagnosticSimulatorMailboxError.unavailable
    }
    guard let command: DiagnosticSimulatorCommand = try read(commandURL) else { return nil }
    try Self.validate(command, marker: marker)
    try FileManager.default.removeItem(at: commandURL)
    return command
  }

  public func complete(
    command: DiagnosticSimulatorCommand,
    status: DiagnosticSimulatorReceipt.Status,
    message: String? = nil
  ) throws {
    guard let marker = try readMarker() else {
      throw DiagnosticSimulatorMailboxError.unavailable
    }
    try Self.validate(command, marker: marker)
    // Never echo payload contents or arbitrary errors into the command channel.
    guard message.map({ $0.utf8.count <= 1024 }) ?? true else {
      throw DiagnosticSimulatorMailboxError.oversized
    }
    try write(
      DiagnosticSimulatorReceipt(
        version: Self.version,
        commandID: command.id,
        nonce: marker.nonce,
        status: status,
        message: message
      ),
      to: receiptURL
    )
  }

  public func readReceipt() throws -> DiagnosticSimulatorReceipt? {
    guard let marker = try readMarker() else { return nil }
    guard let receipt: DiagnosticSimulatorReceipt = try read(receiptURL) else { return nil }
    guard receipt.version == Self.version, receipt.nonce == marker.nonce else {
      throw DiagnosticSimulatorMailboxError.invalidCommand
    }
    return receipt
  }

  private static func validate(
    _ command: DiagnosticSimulatorCommand,
    marker: DiagnosticSimulatorMarker
  ) throws {
    guard command.version == version, command.nonce == marker.nonce,
      command.storeID == marker.storeID,
      (command.kind == .restore) == (command.snapshot != nil),
      command.snapshot.map({ $0.privacy == .sensitive }) ?? true
    else { throw DiagnosticSimulatorMailboxError.invalidCommand }
    guard command.snapshot.map({ $0.data.count <= maxSnapshotBytes }) ?? true else {
      throw DiagnosticSimulatorMailboxError.oversized
    }
  }

  private static func validIdentifier(_ string: String) -> Bool {
    !string.isEmpty && string.utf8.count <= 256
  }

  private static func rejectLink(_ url: URL) throws {
    if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
      throw DiagnosticSimulatorMailboxError.symbolicLink
    }
  }

  private func removeIfPresent(_ url: URL) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try Self.rejectLink(url)
    try FileManager.default.removeItem(at: url)
  }

  private func read<T: Decodable>(_ url: URL) throws -> T? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    try Self.rejectLink(url)
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: Self.maxFileBytes + 1) ?? Data()
    guard data.count <= Self.maxFileBytes else {
      throw DiagnosticSimulatorMailboxError.oversized
    }
    return try JSONDecoder().decode(T.self, from: data)
  }

  private func write<T: Encodable>(_ value: T, to url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) { try Self.rejectLink(url) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard data.count <= Self.maxFileBytes else {
      throw DiagnosticSimulatorMailboxError.oversized
    }
    try data.write(to: url, options: .atomic)
  }
}

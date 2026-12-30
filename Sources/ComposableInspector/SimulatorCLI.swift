#if os(macOS)
  import Foundation

  /// Executes only Xcode's local, documented simulator commands; arguments never pass through a shell.
  struct SimulatorCLI: Sendable {
    enum Failure: LocalizedError {
      case unexpectedStatus(Int32, String)
      case timeout
      case outputTooLarge
      case missingApp
      case invalidBundleIdentifier

      var errorDescription: String? {
        switch self {
        case let .unexpectedStatus(code, detail):
          return "Simulator command failed (\(code)). \(detail)"
        case .timeout:
          return "Simulator command timed out. Check Xcode and Simulator, then try again."
        case .outputTooLarge: return "Simulator output exceeded the local safety limit."
        case .missingApp: return "Select a built simulator .app bundle."
        case .invalidBundleIdentifier: return "Enter a valid app bundle identifier."
        }
      }
    }

    func devices() async throws -> [SimulatorDevice] {
      let result = try await command(["list", "devices", "available", "--json"])
      return try SimulatorDevice.decodeList(result)
    }

    func boot(_ device: UUID) async throws {
      _ = try await command(["boot", device.uuidString], timeout: 45)
    }

    func install(_ device: UUID, app: URL) async throws {
      guard app.isFileURL, app.pathExtension.lowercased() == "app",
        FileManager.default.fileExists(atPath: app.path)
      else { throw Failure.missingApp }
      _ = try await command(["install", device.uuidString, app.path], timeout: 90)
    }

    func launch(_ device: UUID, bundleIdentifier: SimulatorBundleIdentifier) async throws {
      _ = try await command(["launch", device.uuidString, bundleIdentifier.value], timeout: 45)
    }

    func dataContainer(_ device: UUID, bundleIdentifier: SimulatorBundleIdentifier) async throws
      -> URL
    {
      let data = try await command([
        "get_app_container", device.uuidString, bundleIdentifier.value, "data",
      ])
      guard
        let path = String(data: data, encoding: .utf8)?.trimmingCharacters(
          in: .whitespacesAndNewlines
        ),
        path.hasPrefix("/"), !path.contains("\n"), path != "/"
      else { throw SimulatorControlTargetError.invalidContainer }
      let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
      return url
    }

    func openSimulator() async throws {
      _ = try await Self.run(
        executable: "/usr/bin/open",
        arguments: ["-a", "Simulator"],
        timeout: 15
      )
    }

    /// Read-only device pixels, scoped to the explicitly selected simulator UUID. Unlike
    /// global desktop/window capture, this needs no Screen Recording permission and cannot
    /// accidentally capture another application or Simulator window.
    func screenshot(_ device: UUID) async throws -> Data {
      let directory = try Self.makeTemporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      let file = directory.appending(path: "preview.png")
      _ = try await command(["io", device.uuidString, "screenshot", file.path], timeout: 15)
      let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 32 * 1024 * 1024 else { throw Failure.outputTooLarge }
      return try Data(contentsOf: file)
    }

    private func command(_ arguments: [String], timeout: TimeInterval = 20) async throws -> Data {
      try await Self.run(
        executable: "/usr/bin/xcrun",
        arguments: ["simctl"] + arguments,
        timeout: timeout
      )
    }

    private static func run(
      executable: String,
      arguments: [String],
      timeout: TimeInterval
    ) async throws -> Data {
      try await Task.detached(priority: .userInitiated) {
        try runSynchronously(executable: executable, arguments: arguments, timeout: timeout)
      }.value
    }

    private static func makeTemporaryDirectory() throws -> URL {
      let directory = FileManager.default.temporaryDirectory
        .appending(path: "ComposableInspector-\(UUID().uuidString)")
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      return directory
    }

    /// File-backed subprocess output avoids pipe-buffer deadlocks, and is always deleted.
    private static func runSynchronously(
      executable: String,
      arguments: [String],
      timeout: TimeInterval
    ) throws -> Data {
      let directory = try makeTemporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      let stdoutURL = directory.appending(path: "stdout")
      let stderrURL = directory.appending(path: "stderr")
      _ = FileManager.default.createFile(
        atPath: stdoutURL.path,
        contents: nil,
        attributes: [.posixPermissions: 0o600]
      )
      _ = FileManager.default.createFile(
        atPath: stderrURL.path,
        contents: nil,
        attributes: [.posixPermissions: 0o600]
      )
      let stdout = try FileHandle(forWritingTo: stdoutURL)
      let stderr = try FileHandle(forWritingTo: stderrURL)
      defer {
        try? stdout.close()
        try? stderr.close()
      }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = arguments
      process.standardOutput = stdout
      process.standardError = stderr
      try process.run()
      let deadline = ProcessInfo.processInfo.systemUptime + timeout
      while process.isRunning {
        if ProcessInfo.processInfo.systemUptime >= deadline {
          process.terminate()
          throw Failure.timeout
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
      guard process.terminationStatus == 0 else {
        let detail = try? FileHandle(forReadingFrom: stderrURL)
        defer { try? detail?.close() }
        let bytes = (try? detail?.read(upToCount: 4096)) ?? nil
        throw Failure.unexpectedStatus(
          process.terminationStatus,
          bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        )
      }
      let size = try stdoutURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 16 * 1024 * 1024 else { throw Failure.outputTooLarge }
      return try Data(contentsOf: stdoutURL)
    }
  }
#endif

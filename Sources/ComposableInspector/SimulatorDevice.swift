import Foundation

/// Shape of the documented `xcrun simctl list devices available --json` response.
struct SimulatorDevice: Codable, Hashable, Identifiable, Sendable {
  let udid: UUID
  let name: String
  let state: String
  let isAvailable: Bool?
  let runtime: String

  var id: UUID { udid }
  var isBooted: Bool { state == "Booted" }
  var canBoot: Bool { state == "Shutdown" }

  var runtimeName: String {
    let identifier = runtime.split(separator: ".").last.map(String.init) ?? runtime
    guard let separator = identifier.firstIndex(of: "-") else { return identifier }
    let version = identifier[identifier.index(after: separator)...]
      .replacingOccurrences(of: "-", with: ".")
    return "\(identifier[..<separator]) \(version)"
  }

  private struct ListedDevice: Decodable {
    let udid: UUID
    let name: String
    let state: String
    let isAvailable: Bool?
  }

  private struct List: Decodable {
    let devices: [String: [ListedDevice]]
  }

  static func decodeList(_ data: Data) throws -> [Self] {
    let list = try JSONDecoder().decode(List.self, from: data)
    return list.devices.flatMap { runtime, devices in
      devices.filter { $0.isAvailable != false }.map {
        Self(
          udid: $0.udid,
          name: $0.name,
          state: $0.state,
          isAvailable: $0.isAvailable,
          runtime: runtime
        )
      }
    }
    .sorted {
      if $0.isBooted != $1.isBooted { return $0.isBooted }
      if $0.runtime != $1.runtime { return $0.runtime > $1.runtime }
      if $0.name != $1.name {
        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
      }
      return $0.udid.uuidString < $1.udid.uuidString
    }
  }
}

struct SimulatorBundleIdentifier: Hashable, Sendable {
  let value: String

  init?(_ raw: String) {
    let components = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count >= 2,
      components.allSatisfy({ component in
        !component.isEmpty
          && component.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
          }
      })
    else { return nil }
    value = raw
  }
}

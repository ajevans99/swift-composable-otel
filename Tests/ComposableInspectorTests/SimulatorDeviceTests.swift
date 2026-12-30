import Foundation
import Testing

@testable import ComposableInspector

@Test
func simulatorListDecodesOnlyAvailableDevicesAndPreservesSelectionID() throws {
  let json = Data(
    """
    {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-2":[
      {"udid":"10000000-0000-0000-0000-000000000001","name":"iPhone 17","state":"Shutdown","isAvailable":true},
      {"udid":"10000000-0000-0000-0000-000000000002","name":"iPhone 17 Pro","state":"Booted","isAvailable":true},
      {"udid":"10000000-0000-0000-0000-000000000003","name":"Unavailable","state":"Shutdown","isAvailable":false}
    ]}}
    """.utf8
  )
  let devices = try SimulatorDevice.decodeList(json)
  #expect(devices.count == 2)
  #expect(devices.first?.isBooted == true)
  #expect(devices.first?.id.uuidString == "10000000-0000-0000-0000-000000000002")
  #expect(devices.first?.runtimeName == "iOS 26.2")
  #expect(devices.last?.canBoot == true)
}

@Test
func bundleIdentifiersAreStructuredAndNeverShellFragments() {
  #expect(SimulatorBundleIdentifier("com.atlasapps.momentum")?.value == "com.atlasapps.momentum")
  #expect(SimulatorBundleIdentifier("com.atlas-apps.preview") != nil)
  #expect(SimulatorBundleIdentifier("com..example") == nil)
  #expect(SimulatorBundleIdentifier("--help") == nil)
  #expect(SimulatorBundleIdentifier("a.b; open Safari") == nil)
}

import Foundation
import XCTest
@testable import AugmaDesktopDemo

final class LegacyBundleMigrationTests: XCTestCase {
  func testWorkspaceFileDefaultURLKeepsPrimaryPathForOfficialAndLegacyBundleIDs() {
    let support = URL(fileURLWithPath: "/tmp/augma-support-fixture", isDirectory: true)
    let expectedPrimary = support.appending(path: "Augma/workspace.json")

    XCTAssertEqual(
      WorkspaceFile.defaultURL(bundleIdentifier: AppBundleIdentity.official, applicationSupportDirectory: support),
      expectedPrimary
    )
    XCTAssertEqual(
      WorkspaceFile.defaultURL(bundleIdentifier: AppBundleIdentity.legacy, applicationSupportDirectory: support),
      expectedPrimary
    )
    XCTAssertEqual(
      WorkspaceFile.defaultURL(bundleIdentifier: nil, applicationSupportDirectory: support),
      expectedPrimary
    )
    XCTAssertEqual(
      WorkspaceFile.defaultURL(bundleIdentifier: "fun.yunle.augma.verify", applicationSupportDirectory: support),
      support.appending(components: "Augma", "DevelopmentProfiles", "fun.yunle.augma.verify", "workspace.json")
    )
  }

  func testLegacyDefaultsMigrationCopiesOwnedKeysOnlyOnceAndPreservesNewValues() {
    let suite = "fun.yunle.augma.migration-test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    defaults.set("en-US", forKey: "augma.existing")

    let legacyDomain: [String: Any] = [
      "augma.existing": "zh-CN",
      "augma.mainWindowLayout": "sidebar",
      "augma.nativeScenePreferences.v1": Data([1, 2, 3]),
      "augma.defaults.migrated-from-desktop-demo.v1": false,
      "assistantDSHEnabled": true,
      "craftHub.companion.summaryPath.v1": "/tmp/summary.json",
      "systemMonitorHUDPinned": true,
      "deepSeekEnabled": true,
      "demoWindowAlwaysOnTop": true,
      "NSWindow Frame demo-AppWindow-1": "0 0 800 600",
      "yunleTodoList.123": "abc",
      "captureMicrosoftClientID": "ms-id",
      "com_apple_SwiftUI_Settings_selectedTabIndex": 2,
    ]

    let firstCount = LegacyBundleMigration.migrate(legacyDomain: legacyDomain, to: defaults)
    XCTAssertEqual(firstCount, 7)
    XCTAssertTrue(defaults.bool(forKey: LegacyBundleMigration.completedKey))

    XCTAssertEqual(defaults.string(forKey: "augma.existing"), "en-US")
    XCTAssertEqual(defaults.string(forKey: "augma.mainWindowLayout"), "sidebar")
    XCTAssertEqual(defaults.data(forKey: "augma.nativeScenePreferences.v1"), Data([1, 2, 3]))
    XCTAssertEqual(defaults.bool(forKey: "assistantDSHEnabled"), true)
    XCTAssertEqual(defaults.string(forKey: "craftHub.companion.summaryPath.v1"), "/tmp/summary.json")
    XCTAssertEqual(defaults.bool(forKey: "systemMonitorHUDPinned"), true)
    XCTAssertEqual(defaults.bool(forKey: "deepSeekEnabled"), true)
    XCTAssertEqual(defaults.bool(forKey: "demoWindowAlwaysOnTop"), true)

    XCTAssertNil(defaults.object(forKey: "NSWindow Frame demo-AppWindow-1"))
    XCTAssertNil(defaults.object(forKey: "yunleTodoList.123"))
    XCTAssertNil(defaults.object(forKey: "captureMicrosoftClientID"))
    XCTAssertNil(defaults.object(forKey: "com_apple_SwiftUI_Settings_selectedTabIndex"))

    let secondCount = LegacyBundleMigration.migrate(legacyDomain: ["augma.newLateKey": "value"], to: defaults)
    XCTAssertEqual(secondCount, 0)
    XCTAssertNil(defaults.object(forKey: "augma.newLateKey"))
  }
}

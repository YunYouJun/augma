import Foundation
import XCTest
@testable import AugmaDesktopDemo

final class ImmersiveSystemMenuTests: XCTestCase {
  private var resources: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appending(path: "Localization")
  }

  func testQuickModulesContainHighFrequencyNonDockEntriesWithoutDuplicatesOrPlugin() {
    XCTAssertEqual(ImmersiveSystemMenu.quickModules, [.notes, .focus, .actions, .monitor])
    XCTAssertEqual(Set(ImmersiveSystemMenu.quickModules).count, ImmersiveSystemMenu.quickModules.count)
    XCTAssertFalse(ImmersiveSystemMenu.quickModules.contains(.plugin))
  }

  func testModuleGroupsCoverAllUserFacingModulesWithoutDuplicatesOrPlugin() {
    let grouped = ImmersiveSystemMenu.moduleGroups.flatMap(\.modules)
    let expected = DemoModule.allCases.filter { $0 != .plugin }
    XCTAssertFalse(grouped.contains(.plugin))
    XCTAssertEqual(Set(grouped).count, grouped.count)
    XCTAssertEqual(Set(grouped), Set(expected))
  }

  func testHideTitleIncludesShortcutWhenEnabledAndOmitsWhenDisabled() {
    NativeLocalization.$context.withValue(.init(language: "zh-CN", resources: resources)) {
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionA), "隐藏沉浸界面（⌃⌥A）")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionCommandSpace), "隐藏沉浸界面（⌃⌥⌘Space）")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .disabled), "隐藏沉浸界面")
    }
    NativeLocalization.$context.withValue(.init(language: "en-US", resources: resources)) {
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionA), "Hide Immersive Interface (⌃⌥A)")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionCommandSpace), "Hide Immersive Interface (⌃⌥⌘Space)")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .disabled), "Hide Immersive Interface")
    }
    NativeLocalization.$context.withValue(.init(language: "ja-JP", resources: resources)) {
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionA), "没入インターフェースを非表示（⌃⌥A）")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .controlOptionCommandSpace), "没入インターフェースを非表示（⌃⌥⌘Space）")
      XCTAssertEqual(ImmersiveSystemMenu.hideTitle(for: .disabled), "没入インターフェースを非表示")
    }
  }
}

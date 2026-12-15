import XCTest
@testable import AugmaDesktopDemo

final class YunleTodoBridgeTests: XCTestCase {
  @MainActor
  func testBadgeLocationsCoverCurrentAndLegacyBundles() {
    let paths = YunleTodoBridge.defaultBadgeFileURLs().map(\.path)
    for id in ["fun.yunle.todo", "fun.yunle.todo.dev", "fun.yunle.todo.macos", "fun.yunle.todo.macos.dev"] {
      XCTAssertTrue(paths.contains { $0.hasSuffix("/Containers/\(id)/Data/Library/Application Support/YunleTodo/badge-snapshot.json") })
    }
  }

  @MainActor
  func testReadsBadgeSnapshotWhenInstalledAndResetsWhenMissing() throws {
    let dir = FileManager.default.temporaryDirectory
      .appending(path: "augma-todo-bridge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let snapshotURL = dir.appending(path: "badge-snapshot.json")
    let snapshot = YunleTodoBadgeSnapshot(
      schemaVersion: 1,
      dockBadgeCount: 5,
      myDayOpenCount: 3,
      overdueCount: 2,
      totalOpenCount: 8,
      todayKey: "2026-12-14",
      updatedAt: "2026-12-14T15:10:00Z"
    )
    let encoded = try JSONEncoder().encode(snapshot)
    try encoded.write(to: snapshotURL)

    var installedAppURL: URL? = URL(fileURLWithPath: "/Applications/YunTodo.app")
    let bridge = YunleTodoBridge(
      appURLResolver: { installedAppURL },
      openHandler: { _, _, _ in },
      badgeFileURLs: [snapshotURL],
      observeLifecycle: false
    )

    XCTAssertTrue(bridge.isAppInstalled)
    XCTAssertEqual(bridge.badgeCount, 5)
    XCTAssertEqual(bridge.myDayOpenCount, 3)
    XCTAssertEqual(bridge.overdueCount, 2)

    installedAppURL = nil
    bridge.refreshStatus()
    XCTAssertFalse(bridge.isAppInstalled)
    XCTAssertEqual(bridge.badgeCount, 0)
    XCTAssertEqual(bridge.myDayOpenCount, 0)
    XCTAssertEqual(bridge.overdueCount, 0)
  }

  @MainActor
  func testOpenAppRoutesToDeepLinkWhenInstalledOrWebFallbackWhenMissing() async throws {
    var opened: [(url: URL, appURL: URL?, activates: Bool)] = []
    var installedAppURL: URL? = URL(fileURLWithPath: "/Applications/YunTodo.app")

    let bridge = YunleTodoBridge(
      appURLResolver: { installedAppURL },
      openHandler: { url, appURL, activates in
        opened.append((url, appURL, activates))
      },
      badgeFileURLs: [],
      observeLifecycle: false
    )

    bridge.openApp(view: "important", taskId: "task-42")
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(opened.count, 1)
    XCTAssertEqual(opened[0].url.scheme, "fun.yunle.todo")
    XCTAssertEqual(opened[0].url.host, "open")
    XCTAssertEqual(opened[0].appURL, installedAppURL)
    XCTAssertTrue(opened[0].activates)
    let components = try XCTUnwrap(URLComponents(url: opened[0].url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(components.queryItems?.first(where: { $0.name == "view" })?.value, "important")
    XCTAssertEqual(components.queryItems?.first(where: { $0.name == "taskId" })?.value, "task-42")

    installedAppURL = nil
    bridge.openApp()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(opened.count, 2)
    XCTAssertEqual(opened[1].url, YunleTodoBridge.webURL)
    XCTAssertNil(opened[1].appURL)
    XCTAssertTrue(opened[1].activates)
  }

  @MainActor
  func testDeliverCaptureBuildsSilentQuickAddDeepLinkAndFailsWhenMissing() async throws {
    let appURL = URL(fileURLWithPath: "/Applications/YunTodo.app")
    var opened: [(url: URL, appURL: URL?, activates: Bool)] = []
    var resolved: URL? = appURL

    let bridge = YunleTodoBridge(
      appURLResolver: { resolved },
      openHandler: { url, targetApp, activates in
        opened.append((url, targetApp, activates))
      },
      badgeFileURLs: [],
      observeLifecycle: false
    )

    let noteID = UUID()
    let note = QuickNote(
      id: noteID,
      text: "买鲜牛奶\n全脂一升\n顺便买面包",
      createdAt: .now,
      updatedAt: .now,
      delivery: CaptureDelivery(destination: .yunleTodo)
    )

    let receipt = try await bridge.deliverCapture(note)
    XCTAssertEqual(receipt.destination, .yunleTodo)
    XCTAssertEqual(receipt.remoteID, noteID.uuidString.lowercased())
    XCTAssertEqual(opened.count, 1)
    XCTAssertEqual(opened[0].appURL, appURL)
    XCTAssertFalse(opened[0].activates)

    let url = opened[0].url
    XCTAssertEqual(url.scheme, "fun.yunle.todo")
    XCTAssertEqual(url.host, "quick-add")
    let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    XCTAssertEqual(items["title"], "买鲜牛奶")
    XCTAssertEqual(items["notes"], "全脂一升\n顺便买面包")
    XCTAssertEqual(items["myDay"], "1")
    XCTAssertEqual(items["silent"], "1")
    XCTAssertEqual(items["clientRequestId"], noteID.uuidString.lowercased())

    resolved = nil
    do {
      _ = try await bridge.deliverCapture(note)
      XCTFail("Expected error when YunleTodo.app is not installed")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("云待办"))
    }
  }
}

import AppKit
import Foundation

struct PurgeInstallation: Equatable, Sendable {
  let installed: Bool
  let appURL: URL?
  let version: String?
  let supportsCLI: Bool = false
  let license = "MIT"
  let homepage = URL(string: "https://github.com/jithin-sabu/purge-app")!
}

/// Detection & launcher only; Purge exposes no verified CLI/JSON/MCP contract.
struct PurgeToolClient: Sendable {
  private let candidatesProvider: @Sendable () -> [URL]
  private let openApplication: @MainActor (URL) -> Bool

  init(
    candidatesProvider: @escaping @Sendable () -> [URL] = {
      let home = FileManager.default.homeDirectoryForCurrentUser
      return [
        URL(filePath: "/Applications/Purge.app"),
        home.appendingPathComponent("Applications/Purge.app"),
      ]
    },
    openApplication: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
  ) {
    self.candidatesProvider = candidatesProvider
    self.openApplication = openApplication
  }

  func inspect() -> PurgeInstallation {
    for candidate in candidatesProvider() {
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
            isDirectory.boolValue else {
        continue
      }
      let plistURL = candidate.appendingPathComponent("Contents/Info.plist")
      let version = (NSDictionary(contentsOf: plistURL)?["CFBundleShortVersionString"] as? String)
      return PurgeInstallation(installed: true, appURL: candidate, version: version)
    }
    return PurgeInstallation(installed: false, appURL: nil, version: nil)
  }

  @MainActor
  @discardableResult
  func openInstalledApp() -> Bool {
    guard let appURL = inspect().appURL else { return false }
    return openApplication(appURL)
  }
}

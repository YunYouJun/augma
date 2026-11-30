import AppKit

@MainActor
struct CaptureDestinationOpener {
  var applicationURL: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
  var openApplication: (URL) async throws -> Void = { url in
    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
  }

  func openNotes() async throws {
    guard let url = applicationURL("com.apple.Notes") else {
      throw CaptureError.message(String(appLocalized: "无法打开备忘录。"))
    }
    try await openApplication(url)
  }
}

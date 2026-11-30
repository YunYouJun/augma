import XCTest
@testable import AugmaDesktopDemo

final class CaptureDestinationOpenerTests: XCTestCase {
  @MainActor func testAppleNotesOpensThroughWorkspace() async throws {
    let expected = URL(filePath: "/System/Applications/Notes.app")
    var opened: URL?
    let opener = CaptureDestinationOpener(applicationURL: { id in
      XCTAssertEqual(id, "com.apple.Notes")
      return expected
    }, openApplication: { opened = $0 })
    try await opener.openNotes()
    XCTAssertEqual(opened, expected)
  }
}

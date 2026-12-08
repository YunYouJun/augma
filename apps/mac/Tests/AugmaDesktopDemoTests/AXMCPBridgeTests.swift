import Foundation
import XCTest
@testable import AugmaDesktopDemo

@MainActor
final class AXMCPBridgeTests: XCTestCase {
  private func makeIsolatedModel() -> (model: NativeDemoModel, suite: String, defaults: UserDefaults) {
    let suite = "AugmaAXMCPTests.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    let preferences = NativePreferencesStore(defaults: defaults)
    let space = NativeSpaceStore(observeLifecycle: false)
    let model = NativeDemoModel(preferences: preferences, space: space)
    return (model, suite, defaults)
  }

  private func postMCP(
    url: URL,
    method: String,
    id: Int = 1,
    params: ACPValue = .object([:]),
    auth: String?,
    origin: String? = nil,
    hostOverride: String? = nil
  ) async throws -> (Int, ACPValue) {
    var request = URLRequest(url: url, timeoutInterval: 5)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
    request.setValue(auth, forHTTPHeaderField: "Authorization")
    if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
    if let hostOverride { request.setValue(hostOverride, forHTTPHeaderField: "Host") }
    request.httpBody = try JSONEncoder().encode(ACPValue.object([
      "jsonrpc": .string("2.0"),
      "id": .number(Double(id)),
      "method": .string(method),
      "params": params,
    ]))
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let body = (try? JSONDecoder().decode(ACPValue.self, from: data)) ?? .null
    return (status, body)
  }

  func testExternalToolRegistryOnlyExposesReviewedV1SafeActions() throws {
    let catalog = try AXContractCatalog.loadDefault()
    let descriptors = AXExternalToolRegistry.buildDescriptors(from: catalog)
    let names = Set(descriptors.map(\.tool.name))

    XCTAssertTrue(names.contains("ax_snapshot"))
    XCTAssertTrue(names.contains("ax_read"))

    let writeDescriptors = descriptors.filter { $0.contractElement != nil }
    XCTAssertEqual(writeDescriptors.count, AXExternalToolRegistry.v1SafeWriteKeys.count)

    for descriptor in writeDescriptors {
      let element = try XCTUnwrap(descriptor.contractElement)
      XCTAssertTrue(element.reviewed, "\(element.key) must be reviewed")
      XCTAssertEqual(element.access, "write", "\(element.key) must be write")
      XCTAssertTrue(AXExternalToolRegistry.v1Scenes.contains(element.scene), "\(element.key) must be in v1Scenes")
      XCTAssertNotEqual(element.scene, "panel:cleanup")
      XCTAssertEqual(descriptor.tool.annotations.readOnlyHint, false)
      XCTAssertEqual(descriptor.tool.annotations.destructiveHint, false)
    }

    // Forbidden high-risk, unreviewed, dialog-opening, and self-control tools must never appear.
    for forbidden in [
      "ax_codex_storage_confirm",
      "ax_codex_storage_scan",
      "ax_cleanup_homebrew_execute",
      "ax_cleanup_simulator_execute",
      "ax_project_remove",
      "ax_project_add_folder",
      "ax_project_add_craft_hub",
      "ax_disk_usage_choose",
      "ax_assistant_external_mcp_toggle",
      "ax_assistant_external_mcp_copy_config",
      "ax_native_assistant_submit",
      "ax_native_assistant_record",
      "ax_native_browser_open_external",
    ] {
      XCTAssertFalse(names.contains(forbidden), "Forbidden tool exposed: \(forbidden)")
    }
  }

  func testExternalMCPServerRoundTripSnapshotReadAndActions() async throws {
    let (model, suite, defaults) = makeIsolatedModel()
    defer { defaults.removePersistentDomain(forName: suite) }

    let tempProject = FileManager.default.temporaryDirectory.appendingPathComponent("AugmaAXProject-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempProject, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempProject) }
    let projectID = try XCTUnwrap(model.space.projects.add(folderURL: tempProject))
    model.space.selectedProjectID = nil

    var layoutToggled = 0
    var todosOpened = 0
    let server = ExternalAXMCPServer(
      observeLifecycle: false,
      activeModelProvider: { model },
      toggleLayoutHandler: { layoutToggled += 1 },
      openTodosHandler: { todosOpened += 1 }
    )
    XCTAssertFalse(server.isRunning)

    try await server.start()
    defer { server.stop() }
    XCTAssertTrue(server.isRunning)
    let url = try XCTUnwrap(URL(string: try XCTUnwrap(server.endpointURL)))
    let auth = "Bearer " + (try XCTUnwrap(server.bearerToken))

    let initResponse = try await postMCP(
      url: url,
      method: "initialize",
      id: 1,
      params: .object([
        "protocolVersion": .string("2025-11-25"),
        "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("test-client"), "version": .string("1")]),
      ]),
      auth: auth
    )
    XCTAssertEqual(initResponse.0, 200)
    XCTAssertEqual(initResponse.1["result"]["serverInfo"]["name"].string, "Augma AX MCP Adapter")

    let listResponse = try await postMCP(url: url, method: "tools/list", id: 2, auth: auth)
    XCTAssertEqual(listResponse.0, 200)
    XCTAssertEqual(listResponse.1["result"]["tools"].array.count, server.exposedToolCount)

    // Switch space scene -> city
    let sceneCall = try await postMCP(url: url, method: "tools/call", id: 3, params: .object([
      "name": .string("ax_native_space_scene"),
      "arguments": .object(["value": .string("city")]),
    ]), auth: auth)
    XCTAssertEqual(sceneCall.0, 200)
    XCTAssertEqual(sceneCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.selection, .space)
    XCTAssertEqual(model.space.sceneID, .city)

    // Read a reviewed control and an unreviewed control via ax_read
    let readScene = try await postMCP(url: url, method: "tools/call", id: 4, params: .object([
      "name": .string("ax_read"),
      "arguments": .object(["id": .string("native-space-scene")]),
    ]), auth: auth)
    XCTAssertEqual(readScene.0, 200)
    XCTAssertEqual(readScene.1["result"]["structuredContent"]["value"].string, "city")
    XCTAssertEqual(readScene.1["result"]["structuredContent"]["reviewed"], .bool(true))

    let readUnreviewed = try await postMCP(url: url, method: "tools/call", id: 5, params: .object([
      "name": .string("ax_read"),
      "arguments": .object(["id": .string("project-add-craft-hub")]),
    ]), auth: auth)
    XCTAssertEqual(readUnreviewed.0, 200)
    XCTAssertEqual(readUnreviewed.1["result"]["structuredContent"]["reviewed"], .bool(false))

    // Browser new tab, address input, and switch back to first tab
    let initialTabID = model.browser.activeTabID
    let newTabCall = try await postMCP(url: url, method: "tools/call", id: 6, params: .object([
      "name": .string("ax_native_browser_new_tab"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(newTabCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.browser.tabs.count, 2)
    XCTAssertNotEqual(model.browser.activeTabID, initialTabID)

    let addressCall = try await postMCP(url: url, method: "tools/call", id: 7, params: .object([
      "name": .string("ax_native_browser_address"),
      "arguments": .object(["value": .string("https://augma.yyj.moe")]),
    ]), auth: auth)
    XCTAssertEqual(addressCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.browser.addressInput, "https://augma.yyj.moe")

    let switchTabCall = try await postMCP(url: url, method: "tools/call", id: 8, params: .object([
      "name": .string("ax_native_browser_tab"),
      "arguments": .object(["id": .string(initialTabID.uuidString)]),
    ]), auth: auth)
    XCTAssertEqual(switchTabCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.browser.activeTabID, initialTabID)

    // Toggle HUD
    let initialHud = model.preferences.value.showHud
    let hudCall = try await postMCP(url: url, method: "tools/call", id: 9, params: .object([
      "name": .string("ax_native_space_hud"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(hudCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.preferences.value.showHud, !initialHud)

    // Select project region
    let projectSelectCall = try await postMCP(url: url, method: "tools/call", id: 10, params: .object([
      "name": .string("ax_project_select"),
      "arguments": .object(["id": .string(projectID.uuidString)]),
    ]), auth: auth)
    XCTAssertEqual(projectSelectCall.1["result"]["isError"], .bool(false))
    XCTAssertEqual(model.space.selectedProjectID, projectID)
    XCTAssertEqual(model.space.sceneID, .projects)

    // Snapshot reflects updated state
    let snapshotCall = try await postMCP(url: url, method: "tools/call", id: 11, params: .object([
      "name": .string("ax_snapshot"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(snapshotCall.0, 200)
    XCTAssertEqual(snapshotCall.1["result"]["structuredContent"]["activeScene"].string, "panel:project-regions")

    // Main-window handlers
    _ = try await postMCP(url: url, method: "tools/call", id: 12, params: .object([
      "name": .string("ax_main_layout_toggle"),
      "arguments": .object([:]),
    ]), auth: auth)
    _ = try await postMCP(url: url, method: "tools/call", id: 13, params: .object([
      "name": .string("ax_main_open_todo"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(layoutToggled, 1)
    XCTAssertEqual(todosOpened, 1)
  }

  func testExternalMCPServerSecurityPreconditionsAndRevocation() async throws {
    let (model, suite, defaults) = makeIsolatedModel()
    defer { defaults.removePersistentDomain(forName: suite) }

    let server = ExternalAXMCPServer(observeLifecycle: false, activeModelProvider: { model })
    try await server.start()
    let url = try XCTUnwrap(URL(string: try XCTUnwrap(server.endpointURL)))
    let auth = "Bearer " + (try XCTUnwrap(server.bearerToken))

    // Unauthorized / Origin / Host rejections
    for badAuth in [nil, "Bearer wrong-token"] {
      let resp = try await postMCP(url: url, method: "tools/list", auth: badAuth)
      XCTAssertEqual(resp.0, 403)
    }
    let badOrigin = try await postMCP(url: url, method: "tools/list", auth: auth, origin: "https://example.com")
    XCTAssertEqual(badOrigin.0, 403)
    let badHost = try await postMCP(url: url, method: "tools/list", auth: auth, hostOverride: "evil.example:1234")
    XCTAssertEqual(badHost.0, 403)

    // Disabled precondition failures
    let backCall = try await postMCP(url: url, method: "tools/call", params: .object([
      "name": .string("ax_native_browser_back"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(backCall.1["result"]["isError"], .bool(true))

    let pinCall = try await postMCP(url: url, method: "tools/call", params: .object([
      "name": .string("ax_native_space_pin"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(pinCall.1["result"]["isError"], .bool(true))

    let unknownTool = try await postMCP(url: url, method: "tools/call", params: .object([
      "name": .string("ax_project_remove"),
      "arguments": .object([:]),
    ]), auth: auth)
    XCTAssertEqual(unknownTool.1["result"]["isError"], .bool(true))

    let unknownRead = try await postMCP(url: url, method: "tools/call", params: .object([
      "name": .string("ax_read"),
      "arguments": .object(["id": .string("nonexistent-control-id")]),
    ]), auth: auth)
    XCTAssertEqual(unknownRead.1["result"]["isError"], .bool(true))

    // Revocation on stop
    server.stop()
    XCTAssertFalse(server.isRunning)
    do {
      _ = try await postMCP(url: url, method: "tools/list", auth: auth)
      XCTFail("Stopped server must refuse new requests")
    } catch {
      // Expected connection refusal after listener cancellation
    }
  }

  func testExternalNodeClientLiveRoundTrip() async throws {
    let (model, suite, defaults) = makeIsolatedModel()
    defer { defaults.removePersistentDomain(forName: suite) }

    let server = ExternalAXMCPServer(observeLifecycle: false, activeModelProvider: { model })
    try await server.start()
    defer { server.stop() }
    let endpointURL = try XCTUnwrap(server.endpointURL)
    let bearerToken = try XCTUnwrap(server.bearerToken)
    let initialScale = model.space.viewScale

    let script = """
    const url = process.env.AUGMA_MCP_URL;
    const token = process.env.AUGMA_MCP_TOKEN;
    const headers = {
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-11-25',
      'Authorization': `Bearer ${token}`,
    };
    async function rpc(id, method, params = {}) {
      const res = await fetch(url, {
        method: 'POST',
        headers,
        body: JSON.stringify({ jsonrpc: '2.0', id, method, params }),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      return res.json();
    }
    const started = performance.now();
    const init = await rpc(1, 'initialize', {
      protocolVersion: '2025-11-25',
      capabilities: {},
      clientInfo: { name: 'node-external-client', version: '1.0.0' },
    });
    const list = await rpc(2, 'tools/list');
    const snap = await rpc(3, 'tools/call', { name: 'ax_snapshot', arguments: {} });
    const zoom = await rpc(4, 'tools/call', { name: 'ax_native_space_zoom_in', arguments: {} });
    const elapsedMs = Math.round((performance.now() - started) * 100) / 100;
    console.log(JSON.stringify({
      serverName: init.result.serverInfo.name,
      toolCount: list.result.tools.length,
      initialScene: snap.result.structuredContent.activeScene,
      zoomOk: zoom.result.structuredContent.ok,
      newScene: zoom.result.structuredContent.activeScene,
      elapsedMs,
    }));
    """

    let result = try await Self.runNode(script: script, env: [
      "AUGMA_MCP_URL": endpointURL,
      "AUGMA_MCP_TOKEN": bearerToken,
    ])
    XCTAssertEqual(result.exitCode, 0, "External node MCP client failed: \(result.stderr)")
    let summaryData = try XCTUnwrap(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8))
    let summary = try XCTUnwrap(try JSONSerialization.jsonObject(with: summaryData) as? [String: Any])
    XCTAssertEqual(summary["serverName"] as? String, "Augma AX MCP Adapter")
    XCTAssertEqual(summary["toolCount"] as? Int, server.exposedToolCount)
    XCTAssertEqual(summary["zoomOk"] as? Bool, true)
    XCTAssertEqual(summary["newScene"] as? String, "panel:space")
    XCTAssertGreaterThan(model.space.viewScale, initialScale)
    print("AUGMA_EXTERNAL_MCP_ROUNDTRIP", result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))

    server.stop()
    let afterStop = try await Self.runNode(script: script, env: [
      "AUGMA_MCP_URL": endpointURL,
      "AUGMA_MCP_TOKEN": bearerToken,
    ])
    XCTAssertNotEqual(afterStop.exitCode, 0, "External client must fail after server stops")
  }

  private static func runNode(script: String, env: [String: String]) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
    try await Task.detached {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      process.arguments = ["node", "-e", script]
      var environment = ProcessInfo.processInfo.environment
      for (k, v) in env { environment[k] = v }
      process.environment = environment
      let outPipe = Pipe()
      let errPipe = Pipe()
      process.standardOutput = outPipe
      process.standardError = errPipe
      try process.run()
      process.waitUntilExit()
      let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      return (process.terminationStatus, stdout, stderr)
    }.value
  }
}

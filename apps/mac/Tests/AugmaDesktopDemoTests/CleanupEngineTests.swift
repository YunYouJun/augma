import Foundation
import XCTest
@testable import AugmaDesktopDemo

private final class LockedValue<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: T

  init(_ value: T) {
    self.storage = value
  }

  func withLock<R>(_ body: (inout T) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&storage)
  }
}

final class CleanupEngineTests: XCTestCase {
  private func makeTempDirectory(name: String = UUID().uuidString) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("augma-cleanup-engine-tests-\(name)")
      .standardizedFileURL.resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func writeFile(_ url: URL, size: Int, modifiedDaysAgo days: Int) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = Data(repeating: 0x41, count: size)
    try data.write(to: url)
    let date = Date(timeIntervalSinceNow: -Double(days) * 86_400)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }

  func testNativeFileCleanupEngineScanPrepareRunAndGuards() async throws {
    let tempHome = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let dmgURL = tempHome.appendingPathComponent("Downloads/old-installer.dmg")
    let derivedDir = tempHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/SampleApp-abc")
    let derivedURL = derivedDir.appendingPathComponent("build.bin")
    try writeFile(dmgURL, size: 4096, modifiedDaysAgo: 10)
    try writeFile(derivedURL, size: 16_384, modifiedDaysAgo: 12)
    let staleDerivedDate = Date(timeIntervalSinceNow: -12 * 86_400)
    try FileManager.default.setAttributes([.modificationDate: staleDerivedDate], ofItemAtPath: derivedDir.path)

    let trashed = LockedValue<[URL]>([])
    let freeSpace = LockedValue<Int64>(10_000_000)
    let scanner = SystemCleanupScanner(
      home: tempHome,
      capacity: { _ in freeSpace.withLock { $0 } },
      trash: { url in
        trashed.withLock { $0.append(url) }
        freeSpace.withLock { $0 += 10_240 }
      }
    )
    let engine = NativeFileCleanupEngine(scanner: scanner, planTTL: 300)

    let caps = await engine.capabilities()
    XCTAssertEqual(caps.id, NativeFileCleanupEngine.engineID)
    XCTAssertTrue(caps.supportsReadOnlyScan)
    XCTAssertTrue(caps.supportsObjectExecution)

    let report = try await engine.scan()
    XCTAssertEqual(report.items.count, 2)
    XCTAssertEqual(report.items.first?.sourceID, CleanupCategory.installers.rawValue)
    XCTAssertEqual(report.sourceSummaries.count, CleanupCategory.allCases.count)
    XCTAssertTrue((report.items.first?.ageDays ?? 0) >= 10)
    XCTAssertFalse(report.items.first?.reason.isEmpty ?? true)
    XCTAssertFalse(report.items.first?.rebuildCost.isEmpty ?? true)

    do {
      _ = try await engine.prepare(scanID: report.scanID, selectedIDs: [])
      XCTFail("Expected emptySelection error")
    } catch let error as CleanupEngineError {
      XCTAssertEqual(error, .emptySelection)
    }

    do {
      _ = try await engine.prepare(scanID: UUID(), selectedIDs: Set(report.items.map(\.id)))
      XCTFail("Expected scanNotFound error")
    } catch let error as CleanupEngineError {
      XCTAssertEqual(error, .scanNotFound)
    }

    let plan = try await engine.prepare(scanID: report.scanID, selectedIDs: Set(report.items.map(\.id)))
    XCTAssertEqual(plan.items.count, 2)
    XCTAssertEqual(plan.totalEstimatedBytes, 4096 + 16_384)

    let receipt = try await engine.run(approvedPlanID: plan.id)
    XCTAssertEqual(receipt.succeededCount, 2)
    XCTAssertEqual(receipt.failedCount, 0)
    XCTAssertEqual(receipt.availableSpaceDelta, 20_480)
    XCTAssertEqual(trashed.withLock { $0.count }, 2)

    do {
      _ = try await engine.run(approvedPlanID: plan.id)
      XCTFail("Expected alreadyExecuted error")
    } catch let error as CleanupEngineError {
      XCTAssertEqual(error, .alreadyExecuted)
    }

    let expiredEngine = NativeFileCleanupEngine(scanner: scanner, planTTL: -1)
    let expiredReport = try await expiredEngine.scan()
    let expiredPlan = try await expiredEngine.prepare(
      scanID: expiredReport.scanID,
      selectedIDs: Set(expiredReport.items.map(\.id))
    )
    do {
      _ = try await expiredEngine.run(approvedPlanID: expiredPlan.id)
      XCTFail("Expected planExpired error")
    } catch let error as CleanupEngineError {
      XCTAssertEqual(error, .planExpired)
    }

    let rawScan = try await scanner.scan()
    let summary = CleanupRuleRanker.offlineSummary(for: rawScan.candidates, incomplete: false)
    XCTAssertTrue(summary.contains("1"))
  }

  func testSystemCleanupScannerPerSourceBudgetIsolation() async throws {
    let tempHome = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempHome) }

    for index in 0..<8 {
      try writeFile(
        tempHome.appendingPathComponent("Downloads/installer-\(index).dmg"),
        size: 1024,
        modifiedDaysAgo: 9
      )
    }
    let appADir = tempHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/AppA")
    try writeFile(appADir.appendingPathComponent("data.bin"), size: 2048, modifiedDaysAgo: 10)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -10 * 86_400)],
      ofItemAtPath: appADir.path
    )

    let scanner = SystemCleanupScanner(home: tempHome, maximumEntries: 3)
    let scan = try await scanner.scan()
    let installersSummary = scan.sourceSummaries.first { $0.id == CleanupCategory.installers.rawValue }
    let xcodeSummary = scan.sourceSummaries.first { $0.id == CleanupCategory.xcode.rawValue }
    XCTAssertEqual(installersSummary?.incomplete, true)
    XCTAssertEqual(xcodeSummary?.incomplete, false)
    XCTAssertEqual(xcodeSummary?.candidateCount, 1)
  }

  func testSystemCleanupScannerLstatPerformanceOn1000Files() async throws {
    let tempHome = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let derivedApp = tempHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/BenchApp")
    try FileManager.default.createDirectory(at: derivedApp, withIntermediateDirectories: true)
    let staleDate = Date(timeIntervalSinceNow: -10 * 86_400)
    let payload = Data(repeating: 0x5A, count: 512)
    for i in 0..<1000 {
      let url = derivedApp.appendingPathComponent("obj-\(i).o")
      try payload.write(to: url)
      try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: url.path)
    }
    try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: derivedApp.path)

    let scanner = SystemCleanupScanner(home: tempHome, maximumEntries: 5000, maximumDuration: 10)
    let started = ContinuousClock.now
    let result = try await scanner.scan()
    let elapsed = started.duration(to: .now)
    let elapsedMs = Double(elapsed.components.seconds) * 1000.0
      + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0

    XCTAssertEqual(result.candidates.count, 1)
    XCTAssertGreaterThanOrEqual(result.candidates.first?.bytes ?? 0, 1000 * 512)
    XCTAssertFalse(result.incomplete)
    print(String(format: "AUGMA_BENCH_CLEANUP files=1000 candidates=%d elapsedMs=%.2f", result.candidates.count, elapsedMs))
  }

  func testHomebrewCleanupEngineSeam() async throws {
    let calls = LockedValue<[[String]]>([])
    let space = LockedValue<Int64>(5_000_000)
    let client = HomebrewCleanupClient(
      executable: URL(filePath: "/opt/homebrew/bin/brew"),
      run: { _, args in
        calls.withLock { $0.append(args) }
        if args == ["--version"] {
          return CleanupCommandResult(status: 0, output: "Homebrew 7.0.12\n", diagnostics: "")
        }
        if args == ["cleanup", "--dry-run"] {
          return CleanupCommandResult(
            status: 0,
            output: "Would remove: /opt/homebrew/Caches/foo.bottle.tar.gz\n==> This operation would free approximately 120.5MB of disk space.\n",
            diagnostics: ""
          )
        }
        if args == ["cleanup"] {
          space.withLock { $0 += 126_353_408 }
          return CleanupCommandResult(
            status: 0,
            output: "==> This operation has freed approximately 120.5MB of disk space.\n",
            diagnostics: ""
          )
        }
        XCTFail("Unexpected brew args: \(args)")
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      },
      controlledEnvironment: { true },
      capacity: { space.withLock { $0 } }
    )
    let engine = HomebrewCleanupEngine(client: client, installed: { true })
    let report = try await engine.scan()
    XCTAssertEqual(report.items.count, 1)

    let plan = try await engine.prepare(scanID: report.scanID, selectedIDs: Set(report.items.map(\.id)))
    let receipt = try await engine.run(approvedPlanID: plan.id)
    XCTAssertEqual(receipt.succeededCount, 1)
    XCTAssertNotNil(receipt.toolReportedBytes)
    XCTAssertEqual(receipt.availableSpaceDelta, 126_353_408)
  }

  func testDockerBuildCacheClientLocalAndRemoteGuards() async throws {
    let remoteClient = DockerBuildCacheClient(
      discoverExecutable: { URL(filePath: "/opt/homebrew/bin/docker") },
      run: { _, args, _ in
        if args == ["--version"] {
          return CleanupCommandResult(status: 0, output: "Docker version 29.10.1\n", diagnostics: "")
        }
        if args.starts(with: ["context", "inspect"]) {
          return CleanupCommandResult(
            status: 0,
            output: "prod ssh://deploy@prod.internal\n",
            diagnostics: ""
          )
        }
        XCTFail("Remote context should abort before df/prune: \(args)")
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      }
    )

    let remotePreview = try await remoteClient.preview()
    XCTAssertFalse(remotePreview.canExecute)
    XCTAssertNotNil(remotePreview.restriction)

    let remoteReport = try await remoteClient.scan()
    do {
      _ = try await remoteClient.prepare(scanID: remoteReport.scanID, selectedIDs: Set(remoteReport.items.map(\.id)))
      XCTFail("Expected remote context cleanup refusal")
    } catch let error as CleanupEngineError {
      if case .unsupportedAction = error { } else { XCTFail("Unexpected error: \(error)") }
    }

    let commands = LockedValue<[[String]]>([])
    let freeBytes = LockedValue<Int64>(1_000_000_000)
    let localClient = DockerBuildCacheClient(
      discoverExecutable: { URL(filePath: "/opt/homebrew/bin/docker") },
      run: { _, args, _ in
        commands.withLock { $0.append(args) }
        if args == ["--version"] {
          return CleanupCommandResult(status: 0, output: "Docker version 29.10.1\n", diagnostics: "")
        }
        if args.starts(with: ["context", "inspect"]) {
          return CleanupCommandResult(
            status: 0,
            output: "desktop-linux unix:///Users/me/.docker/run/docker.sock\n",
            diagnostics: ""
          )
        }
        if args.starts(with: ["system", "df"]) {
          return CleanupCommandResult(
            status: 0,
            output: """
            {"Type":"Images","Size":"10GB","Reclaimable":"2GB","TotalCount":"3"}
            {"Type":"Build Cache","Size":"1.5GB","Reclaimable":"500MB","TotalCount":"12"}
            """,
            diagnostics: ""
          )
        }
        if args == ["builder", "prune", "--force"] {
          freeBytes.withLock { $0 += 500_000_000 }
          return CleanupCommandResult(status: 0, output: "Total reclaimed space: 480MB\n", diagnostics: "")
        }
        XCTFail("Unexpected docker args: \(args)")
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      },
      capacity: { freeBytes.withLock { $0 } }
    )

    let localReport = try await localClient.scan()
    XCTAssertFalse(localReport.incomplete)
    let item = try XCTUnwrap(localReport.items.first)
    XCTAssertEqual(item.actionKind, .toolManagedCleanup)
    XCTAssertGreaterThan(item.bytes, 0)

    let plan = try await localClient.prepare(scanID: localReport.scanID, selectedIDs: [item.id])
    let receipt = try await localClient.run(approvedPlanID: plan.id)
    XCTAssertEqual(receipt.succeededCount, 1)
    XCTAssertEqual(receipt.availableSpaceDelta, 500_000_000)
    XCTAssertEqual(receipt.toolReportedBytes, DevToolSizeParser.parseBytes("480MB"))
    XCTAssertFalse(commands.withLock { $0 }.contains { $0.contains("container") || $0.contains("volume") })
  }

  func testPnpmAndUvDirectoryCacheClients() async throws {
    let tempRoot = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let pnpmDir = tempRoot.appendingPathComponent("pnpm-store")
    let uvDir = tempRoot.appendingPathComponent("uv-cache")
    try writeFile(pnpmDir.appendingPathComponent("v3/files/ab/chunk"), size: 8192, modifiedDaysAgo: 2)
    try writeFile(uvDir.appendingPathComponent("archive-v0/wheel.whl"), size: 12_288, modifiedDaysAgo: 2)

    let pnpmBytes = LockedValue<UInt64>(8192)
    let pnpmArgs = LockedValue<[[String]]>([])
    let pnpmClient = DirectoryCacheToolClient.pnpm(
      discoverExecutable: { URL(filePath: "/opt/homebrew/bin/pnpm") },
      run: { _, args, _ in
        pnpmArgs.withLock { $0.append(args) }
        if args == ["--version"] { return CleanupCommandResult(status: 0, output: "12.5.1\n", diagnostics: "") }
        if args == ["store", "path"] { return CleanupCommandResult(status: 0, output: pnpmDir.path + "\n", diagnostics: "") }
        if args == ["store", "prune"] {
          pnpmBytes.withLock { $0 = 1024 }
          return CleanupCommandResult(status: 0, output: "", diagnostics: "")
        }
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      },
      capacity: { 1_000_000 },
      measureDirectory: { _ in (pnpmBytes.withLock { $0 }, false) }
    )

    let pnpmPreview = try await pnpmClient.preview()
    XCTAssertTrue(pnpmPreview.canExecute)
    XCTAssertEqual(pnpmPreview.estimatedBytes, 8192)
    let pnpmReceipt = try await pnpmClient.cleanup(previewID: pnpmPreview.id)
    XCTAssertEqual(pnpmReceipt.toolReportedBytes, 7168)
    XCTAssertTrue(pnpmArgs.withLock { $0 }.contains(["store", "prune"]))

    let uvBytes = LockedValue<UInt64>(12_288)
    let uvArgs = LockedValue<[[String]]>([])
    let uvClient = DirectoryCacheToolClient.uv(
      discoverExecutable: { URL(filePath: "/opt/homebrew/bin/uv") },
      run: { _, args, _ in
        uvArgs.withLock { $0.append(args) }
        if args == ["--version"] { return CleanupCommandResult(status: 0, output: "uv 0.12.11\n", diagnostics: "") }
        if args == ["cache", "dir"] { return CleanupCommandResult(status: 0, output: uvDir.path + "\n", diagnostics: "") }
        if args == ["cache", "prune"] {
          uvBytes.withLock { $0 = 0 }
          return CleanupCommandResult(status: 0, output: "", diagnostics: "")
        }
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      },
      capacity: { 2_000_000 },
      measureDirectory: { _ in (uvBytes.withLock { $0 }, false) }
    )

    let uvPreview = try await uvClient.preview()
    XCTAssertTrue(uvPreview.canExecute)
    XCTAssertEqual(uvPreview.estimatedBytes, 12_288)
    let uvReceipt = try await uvClient.cleanup(previewID: uvPreview.id)
    XCTAssertEqual(uvReceipt.toolReportedBytes, 12_288)
    XCTAssertTrue(uvArgs.withLock { $0 }.contains(["cache", "prune"]))
  }

  func testCzkawkaToolClientPinningInstallScanAndReadOnlyBoundary() async throws {
    let tempScope = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempScope) }

    let fileA = tempScope.appendingPathComponent("a.bin")
    let fileB = tempScope.appendingPathComponent("sub/b.bin")
    try writeFile(fileA, size: 4096, modifiedDaysAgo: 1)
    try writeFile(fileB, size: 4096, modifiedDaysAgo: 1)

    let installedFlag = LockedValue<Bool>(false)
    let recordedArgs = LockedValue<[[String]]>([])
    let client = CzkawkaToolClient(
      discoverExecutable: { installedFlag.withLock { $0 } ? URL(filePath: "/opt/homebrew/bin/czkawka_cli") : nil },
      brew: URL(filePath: "/opt/homebrew/bin/brew"),
      controlledEnvironment: { true },
      run: { _, args, _ in
        recordedArgs.withLock { $0.append(args) }
        if args == ["info", "--json=v2", "homebrew/core/czkawka"] {
          let json = """
          {"formulae":[{"name":"czkawka","full_name":"czkawka","tap":"homebrew/core","versions":{"stable":"12.0.2"}}]}
          """
          return CleanupCommandResult(status: 0, output: json, diagnostics: "")
        }
        if args == ["install", "--formula", "homebrew/core/czkawka"] {
          installedFlag.withLock { $0 = true }
          return CleanupCommandResult(status: 0, output: "Installed czkawka 12.0.2\n", diagnostics: "")
        }
        if args == ["--version"] {
          return CleanupCommandResult(status: 0, output: "czkawka_cli 12.0.2\n", diagnostics: "")
        }
        if args.first == "dup", let outIndex = args.firstIndex(of: "--compact-file-to-save"), outIndex + 1 < args.count {
          let outPath = args[outIndex + 1]
          let reportJSON = """
          [
            [
              {"path": "\(fileA.path)", "size": 4096},
              {"path": "\(fileB.path)", "size": 4096}
            ]
          ]
          """
          try reportJSON.write(toFile: outPath, atomically: true, encoding: .utf8)
          return CleanupCommandResult(status: 0, output: "", diagnostics: "")
        }
        return CleanupCommandResult(status: 1, output: "", diagnostics: "")
      }
    )

    let before = try await client.inspect()
    XCTAssertNil(before.version)
    XCTAssertTrue(before.homebrewAvailable)

    let installed = try await client.install()
    XCTAssertEqual(installed.version, "12.0.2")
    XCTAssertTrue(installed.supported)

    let report = try await client.scanDuplicates(in: tempScope)
    XCTAssertEqual(report.groups.count, 1)
    XCTAssertEqual(report.totalDuplicateFiles, 2)
    XCTAssertEqual(report.totalPotentialSavings, 4096)

    // Verify no automatic deletion flags were ever passed.
    let allArgs = recordedArgs.withLock { $0 }.flatMap { $0 }
    XCTAssertFalse(allArgs.contains("-D"))
    XCTAssertFalse(allArgs.contains("--delete-method"))

    // Reject paths escaping scope.
    let escapeJSON = Data(#"[[{"path":"/etc/passwd","size":100},{"path":"\#(fileA.path)","size":100}]]"#.utf8)
    XCTAssertThrowsError(try CzkawkaDuplicateReport.parse(data: escapeJSON, scope: tempScope))
  }

  func testPurgeToolClientDetectsAppAndRejectsCLI() async throws {
    let tempApps = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempApps) }

    let purgeApp = tempApps.appendingPathComponent("Purge.app")
    let contentsDir = purgeApp.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleShortVersionString": "1.2.3"]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

    let openedURL = LockedValue<URL?>(nil)
    let client = PurgeToolClient(
      candidatesProvider: { [purgeApp] },
      openApplication: { url in
        openedURL.withLock { $0 = url }
        return true
      }
    )

    let installation = client.inspect()
    XCTAssertTrue(installation.installed)
    XCTAssertEqual(installation.version, "1.2.3")
    XCTAssertFalse(installation.supportsCLI)
    XCTAssertEqual(installation.license, "MIT")

    let launched = await client.openInstalledApp()
    XCTAssertTrue(launched)
    XCTAssertEqual(openedURL.withLock { $0 }, purgeApp)
  }

  func testReadOnlyComparisonNativeDiskUsageVsMoleAndCzkawkaFixtures() async throws {
    let tempScope = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempScope) }

    let subA = tempScope.appendingPathComponent("dirA")
    let subB = tempScope.appendingPathComponent("dirB")
    try writeFile(subA.appendingPathComponent("dup1.dat"), size: 2048, modifiedDaysAgo: 1)
    try writeFile(subB.appendingPathComponent("dup2.dat"), size: 2048, modifiedDaysAgo: 1)
    try writeFile(subB.appendingPathComponent("unique.dat"), size: 1024, modifiedDaysAgo: 1)

    let nativeSnapshot = try await DiskUsageScanner().scan(tempScope)
    XCTAssertEqual(nativeSnapshot.root.logicalBytes, 5120)
    XCTAssertFalse(nativeSnapshot.root.incomplete)

    let moleJSON = """
    {
      "path": "\(tempScope.path)",
      "scan_status": "complete",
      "total_size": 5120,
      "entries": [
        {"path": "\(subA.path)", "size": 2048, "scan_status": "complete"},
        {"path": "\(subB.path)", "size": 3072, "scan_status": "complete"}
      ]
    }
    """
    let moleReport = try MoleDiskReport.parse(moleJSON, scope: tempScope)
    XCTAssertFalse(moleReport.incomplete)
    XCTAssertEqual(moleReport.measuredBytes, nativeSnapshot.root.logicalBytes)

    let czkawkaJSON = Data("""
    [
      [
        {"path": "\(subA.appendingPathComponent("dup1.dat").path)", "size": 2048},
        {"path": "\(subB.appendingPathComponent("dup2.dat").path)", "size": 2048}
      ]
    ]
    """.utf8)
    let czkawkaReport = try CzkawkaDuplicateReport.parse(data: czkawkaJSON, scope: tempScope)
    XCTAssertEqual(czkawkaReport.totalPotentialSavings, 2048)
    XCTAssertLessThan(czkawkaReport.totalPotentialSavings, nativeSnapshot.root.logicalBytes)
  }
}

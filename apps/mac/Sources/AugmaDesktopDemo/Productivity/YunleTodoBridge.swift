import AppKit
import Combine
import Foundation

struct YunleTodoBadgeSnapshot: Codable, Equatable, Sendable {
  let schemaVersion: Int
  let dockBadgeCount: Int
  let myDayOpenCount: Int
  let overdueCount: Int
  let totalOpenCount: Int
  let todayKey: String
  let updatedAt: String
}

@MainActor
final class YunleTodoBridge: ObservableObject {
  static let webURL = URL(string: "https://todo.yunle.fun")!
  static let openSchemeURL = URL(string: "fun.yunle.todo://open")!
  static let badgeDidChangeNotification = Notification.Name("fun.yunle.todo.badgeDidChange")
  static let bundleIdentifiers = [
    "fun.yunle.todo", "fun.yunle.todo.macos",
    "fun.yunle.todo.dev", "fun.yunle.todo.macos.dev",
  ]

  @Published private(set) var isAppInstalled = false
  @Published private(set) var badgeCount = 0
  @Published private(set) var myDayOpenCount = 0
  @Published private(set) var overdueCount = 0

  private let appURLResolver: () -> URL?
  private let openHandler: (URL, URL?, Bool) async throws -> Void
  private let badgeFileURLs: [URL]
  private var distributedObserver: NSObjectProtocol?
  private var workspaceObservers: [NSObjectProtocol] = []

  init(
    appURLResolver: (() -> URL?)? = nil,
    openHandler: ((URL, URL?, Bool) async throws -> Void)? = nil,
    badgeFileURLs: [URL]? = nil,
    observeLifecycle: Bool = true
  ) {
    self.appURLResolver = appURLResolver ?? {
      for identifier in Self.bundleIdentifiers {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
          return url
        }
      }
      return NSWorkspace.shared.urlForApplication(toOpen: Self.openSchemeURL)
    }
    self.openHandler = openHandler ?? { url, appURL, activates in
      if let appURL {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
      } else {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        _ = try await NSWorkspace.shared.open(url, configuration: config)
      }
    }
    self.badgeFileURLs = badgeFileURLs ?? Self.defaultBadgeFileURLs()
    refreshStatus()

    if observeLifecycle {
      startObserving()
    }
  }

  isolated deinit {
    stopObserving()
  }

  static func defaultBadgeFileURLs(fileManager: FileManager = .default) -> [URL] {
    let home = fileManager.homeDirectoryForCurrentUser
    let sandboxed = bundleIdentifiers.map { identifier in
      home.appendingPathComponent(
        "Library/Containers/\(identifier)/Data/Library/Application Support/YunleTodo/badge-snapshot.json"
      )
    }
    let appSupportBase = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? home.appendingPathComponent("Library/Application Support")
    let fallback = appSupportBase.appendingPathComponent("YunleTodo/badge-snapshot.json")

    var seen = Set<String>()
    var urls: [URL] = []
    for candidate in sandboxed + [fallback] where seen.insert(candidate.path).inserted {
      urls.append(candidate)
    }
    return urls
  }

  func startObserving() {
    guard distributedObserver == nil else { return }
    distributedObserver = DistributedNotificationCenter.default().addObserver(
      forName: Self.badgeDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshStatus()
      }
    }
    workspaceObservers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.refreshStatus()
        }
      }
    )
    workspaceObservers.append(
      NotificationCenter.default.addObserver(
        forName: .NSCalendarDayChanged,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.refreshStatus()
        }
      }
    )
  }

  func stopObserving() {
    if let distributedObserver {
      DistributedNotificationCenter.default().removeObserver(distributedObserver)
      self.distributedObserver = nil
    }
    for observer in workspaceObservers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()
  }

  func refreshStatus() {
    let appURL = appURLResolver()
    isAppInstalled = (appURL != nil)
    guard isAppInstalled, let snapshot = loadLatestBadgeSnapshot() else {
      badgeCount = 0
      myDayOpenCount = 0
      overdueCount = 0
      return
    }
    badgeCount = max(0, snapshot.dockBadgeCount)
    myDayOpenCount = max(0, snapshot.myDayOpenCount)
    overdueCount = max(0, snapshot.overdueCount)
  }

  func openApp(view: String? = nil, listId: String? = nil, taskId: String? = nil) {
    let appURL = appURLResolver()
    isAppInstalled = (appURL != nil)
    guard let appURL else {
      openWeb()
      return
    }
    let url = makeOpenURL(view: view, listId: listId, taskId: taskId)
    let handler = openHandler
    Task {
      try? await handler(url, appURL, true)
    }
  }

  func openWeb() {
    let handler = openHandler
    Task {
      try? await handler(Self.webURL, nil, true)
    }
  }

  func makeOpenURL(view: String? = nil, listId: String? = nil, taskId: String? = nil) -> URL {
    var components = URLComponents()
    components.scheme = "fun.yunle.todo"
    components.host = "open"
    var items: [URLQueryItem] = []
    if let view = view?.trimmingCharacters(in: .whitespacesAndNewlines), !view.isEmpty {
      items.append(URLQueryItem(name: "view", value: view))
    } else if let listId = listId?.trimmingCharacters(in: .whitespacesAndNewlines), !listId.isEmpty {
      items.append(URLQueryItem(name: "listId", value: listId))
    }
    if let taskId = taskId?.trimmingCharacters(in: .whitespacesAndNewlines), !taskId.isEmpty {
      items.append(URLQueryItem(name: "taskId", value: taskId))
    }
    if !items.isEmpty {
      components.queryItems = items
    }
    return components.url ?? Self.openSchemeURL
  }

  func makeQuickAddURL(for note: QuickNote) -> URL {
    let lines = note.text
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    let title = lines.first ?? note.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let notes = lines.dropFirst().joined(separator: "\n")

    var components = URLComponents()
    components.scheme = "fun.yunle.todo"
    components.host = "quick-add"
    var items: [URLQueryItem] = [
      URLQueryItem(name: "title", value: title),
      URLQueryItem(name: "myDay", value: "1"),
      URLQueryItem(name: "silent", value: "1"),
      URLQueryItem(name: "clientRequestId", value: note.id.uuidString.lowercased()),
    ]
    if !notes.isEmpty {
      items.insert(URLQueryItem(name: "notes", value: notes), at: 1)
    }
    components.queryItems = items
    return components.url ?? URL(string: "fun.yunle.todo://quick-add")!
  }

  func deliverCapture(_ note: QuickNote) async throws -> CaptureReceipt {
    let appURL = appURLResolver()
    isAppInstalled = (appURL != nil)
    guard let appURL else {
      throw CaptureError.message(
        String(appLocalized: "未检测到独立的「云待办（YunTodo）」桌面应用，请先安装或使用网页版（todo.yunle.fun）。")
      )
    }
    let quickAddURL = makeQuickAddURL(for: note)
    try await openHandler(quickAddURL, appURL, false)
    return CaptureReceipt(destination: .yunleTodo, remoteID: note.id.uuidString.lowercased())
  }

  private func loadLatestBadgeSnapshot() -> YunleTodoBadgeSnapshot? {
    let candidates: [(url: URL, modified: Date)] = badgeFileURLs.compactMap { url in
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
      return (url, values?.contentModificationDate ?? .distantPast)
    }
    .sorted { $0.modified > $1.modified }

    let decoder = JSONDecoder()
    for candidate in candidates {
      guard let data = try? Data(contentsOf: candidate.url),
            let snapshot = try? decoder.decode(YunleTodoBadgeSnapshot.self, from: data),
            snapshot.schemaVersion >= 1
      else {
        continue
      }
      return snapshot
    }
    return nil
  }
}

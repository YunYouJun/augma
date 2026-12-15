import AppKit
import Combine

@MainActor
final class QuickCaptureStore: ObservableObject {
  @Published private(set) var active: Set<UUID> = []
  @Published private(set) var receipt: CaptureReceipt?
  @Published private(set) var message: String?
  let todoBridge: YunleTodoBridge
  private let workspace: WorkspaceStore
  private let sender: any CaptureSending
  private let destinationOpener: CaptureDestinationOpener
  var showTodos: (() -> Void)?
  private var tasks: [UUID: Task<Void, Never>] = [:]

  init(workspace: WorkspaceStore, todoBridge: YunleTodoBridge = YunleTodoBridge(), sender: (any CaptureSending)? = nil,
       destinationOpener: CaptureDestinationOpener = CaptureDestinationOpener()) {
    self.workspace = workspace
    self.todoBridge = todoBridge
    self.sender = sender ?? NativeCaptureSender(todoBridge: todoBridge)
    self.destinationOpener = destinationOpener
    // A previous process may have exited after the server accepted a write.
    for note in workspace.data.notes where note.delivery?.status == .sending {
      var delivery = note.delivery!
      delivery.status = .uncertain
      delivery.error = CaptureError.uncertain.localizedDescription
      workspace.setDelivery(delivery, for: note.id)
    }
  }

  @discardableResult
  func submit(_ text: String, destination: CaptureDestination? = nil, clearDraft: Bool = false) -> Bool {
    let preferred = destination ?? workspace.data.captureDestination ?? .appleNotes
    let target = preferred == .microsoftToDo ? .yunleTodo : preferred
    guard let id = workspace.enqueueCapture(text, destination: target,
                                          clearDraft: clearDraft) else { return false }
    workspace.setDelivery(initialDelivery(target), for: id)
    send(id)
    return true
  }

  func send(_ id: UUID, confirmedAbsent: Bool = false, destination: CaptureDestination? = nil) {
    guard workspace.writable, !active.contains(id), let note = workspace.data.notes.first(where: { $0.id == id }) else { return }
    guard note.delivery?.destination != .microsoftToDo else { return }
    guard note.delivery?.status != .uncertain || confirmedAbsent || note.delivery?.destination == .yunleTodo else { return }
    var delivery = note.delivery ?? initialDelivery(destination ?? workspace.data.captureDestination ?? .appleNotes)
    delivery.status = .sending
    delivery.error = nil
    workspace.setDelivery(delivery, for: id)
    active.insert(id)
    receipt = nil
    message = String(appLocalized: "正在发送，内容已加入本地待发送列表。")
    tasks[id] = Task { await deliver(id) }
  }

  func waitForDelivery(_ id: UUID) async { await tasks[id]?.value }

  func retargetAndSend(_ id: UUID, destination: CaptureDestination) {
    guard !active.contains(id), let note = workspace.data.notes.first(where: { $0.id == id }),
          note.delivery?.status != .uncertain || note.delivery?.destination == .microsoftToDo else { return }
    workspace.setDelivery(initialDelivery(destination), for: id)
    send(id)
  }

  private func initialDelivery(_ destination: CaptureDestination) -> CaptureDelivery {
    CaptureDelivery(destination: destination)
  }

  private func deliver(_ id: UUID) async {
    defer { active.remove(id); tasks[id] = nil }
    do {
      guard await workspace.flush() else {
        throw CaptureError.message(String(appLocalized: "本地保存失败，尚未发送。请先重试保存或导出内容。"))
      }
      guard var note = workspace.data.notes.first(where: { $0.id == id }), let delivery = note.delivery else { return }
      note.delivery = try await sender.prepare(delivery)
      workspace.setDelivery(note.delivery!, for: id)
      // Bind the target account/list durably before a remote write.
      guard await workspace.flush() else {
        throw CaptureError.message(String(appLocalized: "本地保存失败，尚未发送。请先重试保存或导出内容。"))
      }
      let result = try await sender.send(note)
      workspace.finishDelivery(id)
      let saved = await workspace.flush()
      receipt = result
      message = saved
        ? String(format: String(appLocalized: "已保存到 %@。"), result.destination.title)
        : String(appLocalized: "目标应用已接收，但本地状态保存失败。请重试保存，不要重复发送。")
    } catch {
      guard var delivery = workspace.data.notes.first(where: { $0.id == id })?.delivery else { return }
      if case CaptureError.uncertain = error { delivery.status = .uncertain }
      else { delivery.status = .failed }
      delivery.error = error.localizedDescription
      workspace.setDelivery(delivery, for: id)
      _ = await workspace.flush()
      receipt = nil
      message = error.localizedDescription
    }
  }

  func openDestination(_ destination: CaptureDestination) {
    if destination == .yunleTodo { showTodos?(); return }
    guard destination == .appleNotes else { return }
    Task {
      do {
        try await destinationOpener.openNotes()
        message = String(appLocalized: "已打开备忘录。")
      } catch { message = error.localizedDescription }
    }
  }
}

@MainActor
private final class NativeCaptureSender: CaptureSending {
  let todoBridge: YunleTodoBridge
  init(todoBridge: YunleTodoBridge) { self.todoBridge = todoBridge }

  func prepare(_ delivery: CaptureDelivery) async throws -> CaptureDelivery {
    switch delivery.destination {
    case .yunleTodo:
      todoBridge.refreshStatus()
      guard todoBridge.isAppInstalled else {
        throw CaptureError.message(
          String(appLocalized: "未检测到独立的「云待办（YunTodo）」桌面应用，请先安装或使用网页版（todo.yunle.fun）。")
        )
      }
      return delivery
    case .appleNotes: try await AppleNotesClient().prepare(); return delivery
    case .microsoftToDo: throw CaptureError.message(String(appLocalized: "请检查旧记录后选择新的发送目标。"))
    }
  }

  func send(_ note: QuickNote) async throws -> CaptureReceipt {
    if note.delivery?.destination == .yunleTodo { return try await todoBridge.deliverCapture(note) }
    guard note.delivery?.destination == .appleNotes else {
      throw CaptureError.message(String(appLocalized: "请检查旧记录后选择新的发送目标。"))
    }
    return try await AppleNotesClient().create(text: note.text)
  }
}

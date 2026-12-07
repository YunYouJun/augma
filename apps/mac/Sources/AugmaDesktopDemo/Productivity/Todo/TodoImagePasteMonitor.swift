import AppKit
import SwiftUI

enum TodoPasteInterceptionDecision: Equatable, Sendable {
  case ignore
  case pasteImages(requireImageOnly: Bool)
}

struct TodoImagePasteMonitor: NSViewRepresentable {
  let isEnabled: Bool
  var maxInputCount: () -> Int? = { TodoCloudAttachment.maxAttachmentsPerTask }
  var maxInputBytes: () -> Int = { TodoImagePreparer.maxClipboardBatchBytes }
  let onPasteClipboardInputs: ([TodoClipboardRawInput], Bool, TodoImagePreparationError?) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(
      isEnabled: isEnabled,
      maxInputCount: maxInputCount,
      maxInputBytes: maxInputBytes,
      onPasteClipboardInputs: onPasteClipboardInputs
    )
  }

  func makeNSView(context: Context) -> MonitorAnchorView {
    let view = MonitorAnchorView()
    view.onWindowChange = { [weak coordinator = context.coordinator, weak view] window in
      coordinator?.hostView = view
      coordinator?.hostWindow = window
      coordinator?.syncMonitor()
    }
    context.coordinator.hostView = view
    return view
  }

  func updateNSView(_ nsView: MonitorAnchorView, context: Context) {
    context.coordinator.isEnabled = isEnabled
    context.coordinator.maxInputCount = maxInputCount
    context.coordinator.maxInputBytes = maxInputBytes
    context.coordinator.onPasteClipboardInputs = onPasteClipboardInputs
    context.coordinator.hostView = nsView
    context.coordinator.hostWindow = nsView.window
    context.coordinator.syncMonitor()
  }

  static func dismantleNSView(_ nsView: MonitorAnchorView, coordinator: Coordinator) {
    coordinator.teardown()
  }

  static func shouldInterceptKeyEvent(
    isEnabled: Bool,
    matchesWindow: Bool,
    isKeyWindow: Bool,
    hasAttachedSheet: Bool,
    isVisible: Bool,
    isRepeat: Bool = false,
    modifierFlags: NSEvent.ModifierFlags,
    charactersIgnoringModifiers: String?,
    isSearchFieldResponder: Bool,
    isTextInputResponder: Bool
  ) -> TodoPasteInterceptionDecision {
    guard isEnabled,
          matchesWindow,
          isKeyWindow,
          !hasAttachedSheet,
          isVisible,
          !isRepeat else {
      return .ignore
    }
    let relevantModifiers = modifierFlags.intersection([.command, .option, .control, .shift])
    guard relevantModifiers == .command,
          charactersIgnoringModifiers?.lowercased() == "v" else {
      return .ignore
    }
    if isSearchFieldResponder {
      return .ignore
    }
    return .pasteImages(requireImageOnly: isTextInputResponder)
  }

  private static let searchFieldAccessibilityIdentifiers: Set<String> = [
    "todo-embedded-search",
  ]

  @MainActor
  static func classifyResponder(_ responder: NSResponder?) -> (isSearchField: Bool, isTextInput: Bool) {
    guard let responder else { return (false, false) }
    if responder is NSSearchField {
      return (true, true)
    }
    if let view = responder as? NSView, hasSearchFieldAncestor(view) {
      return (true, true)
    }
    if let text = responder as? NSText {
      if text.delegate is NSSearchField {
        return (true, true)
      }
      if let delegateView = text.delegate as? NSView, hasSearchFieldAncestor(delegateView) {
        return (true, true)
      }
      return (false, true)
    }
    if responder is NSTextField {
      return (false, true)
    }
    return (false, false)
  }

  @MainActor
  private static func hasSearchFieldAncestor(_ view: NSView) -> Bool {
    var current: NSView? = view
    while let node = current {
      if node is NSSearchField {
        return true
      }
      if searchFieldAccessibilityIdentifiers.contains(node.accessibilityIdentifier()) {
        return true
      }
      current = node.superview
    }
    return false
  }

  final class MonitorAnchorView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onWindowChange?(window)
    }

    override func viewDidHide() {
      super.viewDidHide()
      onWindowChange?(window)
    }

    override func viewDidUnhide() {
      super.viewDidUnhide()
      onWindowChange?(window)
    }
  }

  @MainActor
  final class Coordinator {
    var isEnabled: Bool
    var maxInputCount: () -> Int?
    var maxInputBytes: () -> Int
    var onPasteClipboardInputs: ([TodoClipboardRawInput], Bool, TodoImagePreparationError?) -> Void
    weak var hostView: NSView?
    weak var hostWindow: NSWindow?
    private var monitor: Any?

    init(
      isEnabled: Bool,
      maxInputCount: @escaping () -> Int? = { TodoCloudAttachment.maxAttachmentsPerTask },
      maxInputBytes: @escaping () -> Int = { TodoImagePreparer.maxClipboardBatchBytes },
      onPasteClipboardInputs: @escaping ([TodoClipboardRawInput], Bool, TodoImagePreparationError?) -> Void
    ) {
      self.isEnabled = isEnabled
      self.maxInputCount = maxInputCount
      self.maxInputBytes = maxInputBytes
      self.onPasteClipboardInputs = onPasteClipboardInputs
    }

    func syncMonitor() {
      if isEnabled, hostWindow != nil {
        installMonitorIfNeeded()
      } else {
        removeMonitor()
      }
    }

    func teardown() {
      removeMonitor()
      hostView = nil
      hostWindow = nil
    }

    private func installMonitorIfNeeded() {
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self else { return event }
        return self.handleKeyDown(event)
      }
    }

    private func removeMonitor() {
      if let monitor {
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
      }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
      processKeyDown(event, requireKeyWindow: true, pasteboard: .general)
    }

    func processKeyDown(
      _ event: NSEvent,
      requireKeyWindow: Bool = true,
      pasteboard: NSPasteboard = .general
    ) -> NSEvent? {
      guard let hostWindow, let hostView else { return event }
      let responder = TodoImagePasteMonitor.classifyResponder(hostWindow.firstResponder)
      let decision = TodoImagePasteMonitor.shouldInterceptKeyEvent(
        isEnabled: isEnabled,
        matchesWindow: event.window === hostWindow,
        isKeyWindow: !requireKeyWindow || hostWindow.isKeyWindow,
        hasAttachedSheet: hostWindow.attachedSheet != nil,
        isVisible: !hostView.isHiddenOrHasHiddenAncestor,
        isRepeat: event.isARepeat,
        modifierFlags: event.modifierFlags,
        charactersIgnoringModifiers: event.charactersIgnoringModifiers,
        isSearchFieldResponder: responder.isSearchField,
        isTextInputResponder: responder.isTextInput
      )
      guard case .pasteImages(let requireImageOnly) = decision else {
        return event
      }
      guard let remaining = maxInputCount() else {
        return event
      }
      let batch = TodoImagePreparer.extractClipboardBatch(
        from: pasteboard,
        requireImageOnly: requireImageOnly,
        maxCount: remaining,
        maxTotalBytes: maxInputBytes()
      )
      guard !batch.inputs.isEmpty || batch.exceededLimit || batch.tooLargeError != nil else {
        return event
      }
      onPasteClipboardInputs(batch.inputs, batch.exceededLimit, batch.tooLargeError)
      return nil
    }
  }
}

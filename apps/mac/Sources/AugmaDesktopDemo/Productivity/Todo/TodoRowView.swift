import SwiftUI

struct TodoRowView: View {
  let record: YunleTodoRecord
  let showListName: Bool
  let listTitle: String
  let attachmentCount: Int
  let searchHint: String?
  let isSelected: Bool
  let lists: [YunleTodoRecord]
  let now: Date
  var meta: TodoTaskDisplayMeta? = nil
  var showsSelectionHighlight: Bool = true
  var isDropTargeted: Bool = false
  var onSelect: (() -> Void)? = nil

  let onToggleComplete: () -> Void
  let onToggleImportance: () -> Void
  let onToggleMyDay: () -> Void
  let onSetDueDate: (Date?) -> Void
  let onMoveToList: (UUID?) -> Void
  let onDelete: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @State private var hovered = false

  private var rowBackground: Color {
    guard showsSelectionHighlight else { return .clear }
    if isDropTargeted {
      return Color.augmaAccent.opacity(colorScheme == .dark ? 0.18 : 0.11)
    }
    if isSelected {
      return Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.068)
    }
    if hovered {
      return Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.032)
    }
    return .clear
  }

  private func hasMetadata(using resolved: TodoTaskDisplayMeta) -> Bool {
    showListName
      || resolved.checklistProgress != nil
      || resolved.dueDate != nil
      || resolved.isReminderOn
      || resolved.hasRawRecurrence
      || resolved.hasBody
      || attachmentCount > 0
      || searchHint != nil
  }

  var body: some View {
    let resolvedMeta = meta ?? TodoTaskDisplayMeta(record: record)
    let showMeta = hasMetadata(using: resolvedMeta)
    HStack(alignment: .center, spacing: 10) {
      Button(action: onToggleComplete) {
        Image(systemName: record.completed ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 16, weight: .regular))
          .foregroundStyle(record.completed ? Color.augmaCyan : .secondary)
          .frame(width: 22, height: 22)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("todo-toggle-" + record.id.uuidString.lowercased())
      .accessibilityLabel(record.completed ? "标为未完成" : "完成待办")

      VStack(alignment: .leading, spacing: 3) {
        Text(record.title)
          .font(.body)
          .strikethrough(record.completed)
          .foregroundStyle(record.completed ? .secondary : .primary)
          .lineLimit(2)

        if showMeta {
          metadataRow(using: resolvedMeta)
        }
      }

      Spacer(minLength: 8)

      Button(action: onToggleImportance) {
        Image(systemName: record.important ? "star.fill" : "star")
          .font(.system(size: 14))
          .foregroundStyle(record.important ? Color.augmaAccent : .secondary)
          .opacity(record.important || hovered || isSelected ? 1.0 : 0.01)
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("todo-star-" + record.id.uuidString.lowercased())
      .accessibilityLabel(record.important ? String(appLocalized: "取消重要标记") : String(appLocalized: "标记为重要"))
    }
    .padding(.horizontal, showsSelectionHighlight ? 10 : 0)
    .padding(.vertical, showsSelectionHighlight ? 7 : 4)
    .background {
      if showsSelectionHighlight {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(rowBackground)
      }
    }
    .overlay {
      if showsSelectionHighlight && isDropTargeted {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .stroke(Color.augmaAccent.opacity(0.65), lineWidth: 1.5)
      }
    }
    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    .onHover { hovered = $0 }
    .modifier(TodoOptionalTapModifier(onTap: onSelect))
    .accessibilityAddTraits(showsSelectionHighlight && isSelected ? [.isSelected] : [])
    .draggable(TodoDragPayload.task(record.id).encoded)
    .contextMenu {
      Button(record.isInMyDay(on: now) ? "从「我的一天」移出" : "添加到「我的一天」",
             systemImage: "sun.max",
             action: onToggleMyDay)
      Button(record.important ? "取消重要标记" : "标记为重要",
             systemImage: record.important ? "star.slash" : "star",
             action: onToggleImportance)
      Button(record.completed ? "标为未完成" : "完成待办",
             systemImage: record.completed ? "circle" : "checkmark.circle",
             action: onToggleComplete)

      Divider()

      Menu("截止日期", systemImage: "calendar") {
        Button("今天") { onSetDueDate(.now) }
        Button("明天") {
          onSetDueDate(Calendar.current.date(byAdding: .day, value: 1, to: .now))
        }
        Button("下周") {
          onSetDueDate(Calendar.current.date(byAdding: .day, value: 7, to: .now))
        }
        if record.dueDate() != nil {
          Divider()
          Button("移除截止时间") { onSetDueDate(nil) }
        }
      }

      Menu("移至清单", systemImage: "folder") {
        Button("收件箱") { onMoveToList(nil) }
          .disabled(record.listID == nil)
        if !lists.isEmpty { Divider() }
        ForEach(lists) { list in
          Button(list.title) { onMoveToList(list.id) }
            .disabled(record.listID == list.id)
        }
      }

      Divider()

      Button("拷贝标题", systemImage: "doc.on.doc") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.title, forType: .string)
      }

      Button("删除待办", systemImage: "trash", role: .destructive, action: onDelete)
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private func metadataRow(using resolved: TodoTaskDisplayMeta) -> some View {
    let startOfToday = Calendar.current.startOfDay(for: now)
    HStack(spacing: 8) {
      if showListName {
        Text(listTitle)
          .lineLimit(1)
      }

      if let progress = resolved.checklistProgress {
        HStack(spacing: 3) {
          Image(systemName: "checklist")
          Text("\(progress.done)/\(progress.total)")
            .monospacedDigit()
        }
        .foregroundStyle(progress.done == progress.total ? Color.augmaHealthy : .secondary)
      }

      if let due = resolved.dueDate {
        let overdue = !record.completed && Calendar.current.startOfDay(for: due) < startOfToday
        let isToday = Calendar.current.isDate(due, inSameDayAs: now)
        HStack(spacing: 3) {
          Image(systemName: "calendar")
          Text(TodoDateCoding.formatDueDate(due, now: now))
        }
        .foregroundStyle(overdue ? Color.augmaCritical : (isToday && !record.completed ? Color.augmaCyan : .secondary))
      }

      if resolved.isReminderOn {
        Image(systemName: "bell.fill")
          .foregroundStyle(record.completed ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.augmaUpload))
      }

      if resolved.hasRawRecurrence {
        Image(systemName: "repeat")
      }

      if resolved.hasBody {
        Image(systemName: "note.text")
      }

      if attachmentCount > 0 {
        HStack(spacing: 2) {
          Image(systemName: "paperclip")
          if attachmentCount > 1 {
            Text("\(attachmentCount)").monospacedDigit()
          }
        }
      }

      if let searchHint {
        Text(searchHint)
          .foregroundStyle(Color.augmaAccent)
          .lineLimit(1)
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }
}

private struct TodoOptionalTapModifier: ViewModifier {
  let onTap: (() -> Void)?

  @ViewBuilder
  func body(content: Content) -> some View {
    if let onTap {
      content.onTapGesture(perform: onTap)
    } else {
      content
    }
  }
}

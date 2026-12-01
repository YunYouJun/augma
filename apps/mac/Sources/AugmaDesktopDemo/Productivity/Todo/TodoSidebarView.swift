import SwiftUI

struct TodoSidebarView: View {
  @ObservedObject var store: YunleTodoStore
  @Binding var scope: TodoScope
  let now: Date
  var isEmbedded: Bool = false
  let onNewList: (_ groupID: String?) -> Void
  let onRenameList: (YunleTodoRecord) -> Void
  let onMergeListToInbox: (YunleTodoRecord) -> Void
  let onDeleteList: (YunleTodoRecord) -> Void
  let onNewGroup: () -> Void
  let onRenameGroup: (TodoListGroup) -> Void

  @FocusState private var sidebarFocused: Bool
  @State private var dropTarget: SidebarDropTarget?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private enum SidebarDropTarget: Hashable {
    case smart(TodoScope)
    case group(String)
    case list(UUID)
    case ungrouped
  }

  private var visibleScopes: [TodoScope] {
    var result: [TodoScope] = [.myDay, .important, .planned, .all, .inbox]
    for group in store.listGroups where group.isExpanded {
      for list in store.lists where list.listGroupInfo?.id == group.id {
        result.append(.list(list.id))
      }
    }
    for list in store.lists where list.listGroupInfo == nil {
      result.append(.list(list.id))
    }
    return result
  }

  var body: some View {
    VStack(spacing: 0) {
      sidebarScroll
      Divider()
      footerBar
    }
    .background {
      if isEmbedded {
        Color.primary.opacity(0.025)
      }
    }
  }

  private var sidebarScroll: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 2) {
        smartRow(.myDay, title: "我的一天", symbol: "sun.max", color: .augmaCyan, accent: .augmaCyan)
          .accessibilityIdentifier("todo-scope-my-day")
          .dropDestination(for: String.self) { items, _ in
            handleDropToSmartView(items) { store.addToMyDay($0, now: .now) }
          } isTargeted: {
            setDropTarget(.smart(.myDay), targeted: $0)
          }
        smartRow(.important, title: "重要", symbol: "star", color: .augmaAccent, accent: .augmaAccent)
          .accessibilityIdentifier("todo-scope-important")
          .dropDestination(for: String.self) { items, _ in
            handleDropToSmartView(items) { id in
              if store.records[id]?.important == false { store.toggleImportance(id) }
            }
          } isTargeted: {
            setDropTarget(.smart(.important), targeted: $0)
          }
        smartRow(.planned, title: "计划内", symbol: "calendar", color: .augmaUpload, accent: .augmaUpload)
          .accessibilityIdentifier("todo-scope-planned")
          .dropDestination(for: String.self) { items, _ in
            handleDropToSmartView(items) { id in
              if store.records[id]?.dueDate() == nil { store.setDueDate(id, date: .now) }
            }
          } isTargeted: {
            setDropTarget(.smart(.planned), targeted: $0)
          }
        smartRow(.all, title: "全部", symbol: "checklist", color: .secondary, accent: .augmaAccent)
          .accessibilityIdentifier("todo-scope-all")

        Divider()
          .padding(.horizontal, 8)
          .padding(.vertical, 6)

        Text("我的清单")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
          .padding(.bottom, 2)

        smartRow(.inbox, title: "收集箱", symbol: "tray", color: .augmaUpload, accent: .augmaUpload)
          .accessibilityIdentifier("todo-scope-inbox")
          .dropDestination(for: String.self) { items, _ in
            handleDropToInbox(items)
          } isTargeted: {
            setDropTarget(.smart(.inbox), targeted: $0)
          }

        ForEach(store.listGroups) { group in
          let members = store.lists.filter { $0.listGroupInfo?.id == group.id }
          TodoSidebarGroupRow(
            name: group.name,
            isExpanded: group.isExpanded,
            collapsedCount: group.isExpanded ? 0 : store.openCount(forGroup: group.id),
            isDropTargeted: dropTarget == .group(group.id),
            onToggle: {
              withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
                store.toggleGroupExpanded(group.id)
              }
            }
          )
          .draggable(TodoDragPayload.group(group.id).encoded)
          .contextMenu {
            Button("在此分组新建清单") { onNewList(group.id) }
            Button("重命名分组…") { onRenameGroup(group) }
            Divider()
            Button("解散分组") { store.ungroup(group.id) }
          }
          .dropDestination(for: String.self) { items, _ in
            handleDropToGroup(items, groupID: group.id)
          } isTargeted: {
            setDropTarget(.group(group.id), targeted: $0)
          }

          if group.isExpanded {
            ForEach(members) { list in
              listRow(list)
                .padding(.leading, 18)
            }
          }
        }

        let ungrouped = store.lists.filter { $0.listGroupInfo == nil }
        ForEach(ungrouped) { list in
          listRow(list)
        }

        Color.clear
          .frame(maxWidth: .infinity, minHeight: 28)
          .contentShape(Rectangle())
          .overlay(alignment: .top) {
            if dropTarget == .ungrouped {
              Capsule()
                .fill(Color.augmaAccent)
                .frame(height: 2)
                .padding(.horizontal, 8)
                .padding(.top, 2)
            }
          }
          .dropDestination(for: String.self) { items, _ in
            handleDropToUngrouped(items)
          } isTargeted: {
            setDropTarget(.ungrouped, targeted: $0)
          }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 8)
    }
    .focusable()
    .focused($sidebarFocused)
    .focusEffectDisabled()
    .onMoveCommand { direction in
      moveScopeSelection(direction)
    }
  }

  private func moveScopeSelection(_ direction: MoveCommandDirection) {
    let scopes = visibleScopes
    guard !scopes.isEmpty else { return }
    switch direction {
    case .down:
      if let idx = scopes.firstIndex(of: scope) {
        scope = scopes[min(idx + 1, scopes.count - 1)]
      } else {
        scope = scopes[0]
      }
    case .up:
      if let idx = scopes.firstIndex(of: scope) {
        scope = scopes[max(idx - 1, 0)]
      } else {
        scope = scopes[scopes.count - 1]
      }
    default:
      break
    }
  }

  private var footerBar: some View {
    HStack(spacing: 8) {
      Button {
        onNewList(nil)
      } label: {
        Label("新建清单", systemImage: "plus")
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("todo-new-list")

      Spacer()

      Button {
        onNewGroup()
      } label: {
        Image(systemName: "folder.badge.plus")
          .accessibilityLabel("新建分组")
      }
      .buttonStyle(.borderless)
      .help("新建分组")
      .accessibilityIdentifier("todo-new-group")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private func smartRow(_ target: TodoScope,
                        title: LocalizedStringKey,
                        symbol: String,
                        color: Color,
                        accent: Color) -> some View {
    TodoSidebarRowButton(
      title: Text(title),
      symbol: symbol,
      iconColor: color,
      accentColor: accent,
      count: store.openCount(for: target, now: now),
      isSelected: scope == target,
      isDropTargeted: dropTarget == .smart(target)
    ) {
      sidebarFocused = true
      scope = target
    }
  }

  private func listRow(_ list: YunleTodoRecord) -> some View {
    let target = TodoScope.list(list.id)
    let listColor = list.listColorPreset.color
    return TodoSidebarRowButton(
      title: Text(verbatim: list.title),
      symbol: list.listIconPreset.symbolName,
      iconColor: listColor,
      accentColor: listColor,
      count: store.openCount(for: target, now: now),
      isSelected: scope == target,
      isDropTargeted: dropTarget == .list(list.id)
    ) {
      sidebarFocused = true
      scope = target
    }
    .draggable(TodoDragPayload.list(list.id).encoded)
    .dropDestination(for: String.self) { items, _ in
      handleDropToListRow(items, targetListID: list.id)
    } isTargeted: {
      setDropTarget(.list(list.id), targeted: $0)
    }
    .contextMenu {
      Button("编辑清单…") { onRenameList(list) }
      if !store.listGroups.isEmpty || list.listGroupInfo != nil {
        Menu("移至分组") {
          if list.listGroupInfo != nil {
            Button("移出分组") { store.assignList(list.id, toGroup: nil) }
            Divider()
          }
          ForEach(store.listGroups) { group in
            Button(group.name) { store.assignList(list.id, toGroup: group.id) }
              .disabled(list.listGroupInfo?.id == group.id)
          }
        }
      }
      Button("合并到收集箱…") { onMergeListToInbox(list) }
      Divider()
      Button("删除清单", role: .destructive) { onDeleteList(list) }
    }
  }

  private func setDropTarget(_ target: SidebarDropTarget, targeted: Bool) {
    if targeted {
      dropTarget = target
    } else if dropTarget == target {
      dropTarget = nil
    }
  }

  private func handleDropToSmartView(_ items: [String], action: (UUID) -> Void) -> Bool {
    var handled = false
    for raw in items {
      guard case .task(let id) = TodoDragPayload.decode(raw, records: store.records),
            store.records[id]?.kind == .task else { continue }
      action(id)
      handled = true
    }
    return handled
  }

  private func handleDropToInbox(_ items: [String]) -> Bool {
    var handled = false
    for raw in items {
      guard case .task(let id) = TodoDragPayload.decode(raw, records: store.records),
            store.records[id]?.kind == .task else { continue }
      store.moveTask(id, toList: nil)
      handled = true
    }
    return handled
  }

  private func handleDropToListRow(_ items: [String], targetListID: UUID) -> Bool {
    var handled = false
    for raw in items {
      switch TodoDragPayload.decode(raw, records: store.records) {
      case .task(let taskID) where store.records[taskID]?.kind == .task:
        store.moveTask(taskID, toList: targetListID)
        handled = true
      case .list(let draggedListID) where draggedListID != targetListID:
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          store.moveList(draggedListID, toTargetList: targetListID)
        }
        handled = true
      default:
        continue
      }
    }
    return handled
  }

  private func handleDropToGroup(_ items: [String], groupID: String) -> Bool {
    var handled = false
    for raw in items {
      switch TodoDragPayload.decode(raw, records: store.records) {
      case .group(let draggedGroupID) where draggedGroupID != groupID:
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          store.moveGroup(draggedGroupID, toTargetGroup: groupID)
        }
        handled = true
      case .list(let draggedListID):
        withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
          store.assignList(draggedListID, toGroup: groupID)
        }
        handled = true
      default:
        continue
      }
    }
    return handled
  }

  private func handleDropToUngrouped(_ items: [String]) -> Bool {
    var handled = false
    for raw in items {
      guard case .list(let draggedListID) = TodoDragPayload.decode(raw, records: store.records) else { continue }
      withAnimation(reduceMotion ? nil : .augma(duration: AugmaMotion.duration)) {
        store.moveListToUngroupedEnd(draggedListID)
      }
      handled = true
    }
    return handled
  }
}

private struct TodoSidebarRowButton: View {
  let title: Text
  let symbol: String
  let iconColor: Color
  let accentColor: Color
  let count: Int
  let isSelected: Bool
  var isDropTargeted: Bool = false
  let action: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @State private var hovered = false

  private var rowBackground: Color {
    if isDropTargeted {
      return Color.augmaAccent.opacity(colorScheme == .dark ? 0.18 : 0.11)
    }
    if isSelected {
      return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.075)
    }
    if hovered {
      return Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
    }
    return .clear
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Capsule()
          .fill(accentColor)
          .frame(width: 3, height: 14)
          .opacity(isSelected ? 1 : 0)

        Image(systemName: symbol)
          .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
          .foregroundStyle(iconColor)
          .frame(width: 18, alignment: .center)

        title
          .font(.callout.weight(isSelected ? .semibold : .regular))
          .foregroundStyle(.primary)
          .lineLimit(1)

        Spacer(minLength: 6)

        if count > 0 {
          Text("\(count)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(isSelected ? Color.primary.opacity(0.72) : .secondary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(rowBackground)
      )
      .overlay {
        if isDropTargeted {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.augmaAccent.opacity(0.65), lineWidth: 1.5)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }
}

private struct TodoSidebarGroupRow: View {
  let name: String
  let isExpanded: Bool
  let collapsedCount: Int
  var isDropTargeted: Bool = false
  let onToggle: () -> Void

  @Environment(\.colorScheme) private var colorScheme
  @State private var hovered = false

  private var rowBackground: Color {
    if isDropTargeted {
      return Color.augmaAccent.opacity(colorScheme == .dark ? 0.18 : 0.11)
    }
    if hovered {
      return Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
    }
    return .clear
  }

  var body: some View {
    Button(action: onToggle) {
      HStack(spacing: 8) {
        Color.clear
          .frame(width: 3, height: 14)

        Image(systemName: "folder")
          .font(.system(size: 13.5))
          .foregroundStyle(.secondary)
          .frame(width: 18, alignment: .center)

        Text(name)
          .font(.callout.weight(.medium))
          .foregroundStyle(.primary)
          .lineLimit(1)

        Spacer(minLength: 6)

        HStack(spacing: 6) {
          if collapsedCount > 0 {
            Text("\(collapsedCount)")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }

          Image(systemName: "chevron.down")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(isExpanded ? 0 : -90))
            .frame(width: 14, alignment: .center)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(rowBackground)
      )
      .overlay {
        if isDropTargeted {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .stroke(Color.augmaAccent.opacity(0.65), lineWidth: 1.5)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
  }
}

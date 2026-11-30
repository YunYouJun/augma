import SwiftUI

struct TodoSidebarView: View {
  @ObservedObject var store: YunleTodoStore
  @Binding var scope: TodoScope
  let now: Date
  let onNewList: (_ groupID: String?) -> Void
  let onRenameList: (YunleTodoRecord) -> Void
  let onDeleteList: (YunleTodoRecord) -> Void
  let onNewGroup: () -> Void
  let onRenameGroup: (TodoListGroup) -> Void

  var body: some View {
    List(selection: $scope) {
      Section {
        smartRow(.myDay, title: "我的一天", symbol: "sun.max", color: .augmaCyan)
          .accessibilityIdentifier("todo-scope-my-day")
          .dropDestination(for: String.self) { items, _ in
            _ = handleDropToSmartView(items, action: { store.addToMyDay($0, now: now) })
          }
        smartRow(.important, title: "重要", symbol: "star", color: .augmaAccent)
          .accessibilityIdentifier("todo-scope-important")
          .dropDestination(for: String.self) { items, _ in
            _ = handleDropToSmartView(items, action: { id in
              if store.records[id]?.important == false { store.toggleImportance(id) }
            })
          }
        smartRow(.planned, title: "计划内", symbol: "calendar", color: .augmaUpload)
          .accessibilityIdentifier("todo-scope-planned")
          .dropDestination(for: String.self) { items, _ in
            _ = handleDropToSmartView(items, action: { id in
              if store.records[id]?.dueDate() == nil { store.setDueDate(id, date: now) }
            })
          }
        smartRow(.all, title: "全部", symbol: "tray.full", color: .secondary)
          .accessibilityIdentifier("todo-scope-all")
        smartRow(.inbox, title: "收件箱", symbol: "tray", color: .secondary)
          .accessibilityIdentifier("todo-scope-inbox")
          .dropDestination(for: String.self) { items, _ in
            _ = handleDropToList(items, targetListID: nil)
          }
      }

      Section("我的清单") {
        ForEach(store.listGroups) { group in
          let members = store.lists.filter { $0.listGroupInfo?.id == group.id }
          DisclosureGroup(
            isExpanded: Binding(
              get: { group.isExpanded },
              set: { _ in store.toggleGroupExpanded(group.id) }
            )
          ) {
            ForEach(members) { list in
              listRow(list)
            }
          } label: {
            Label {
              Text(group.name)
            } icon: {
              Image(systemName: "folder")
                .foregroundStyle(.secondary)
            }
            .badge(group.isExpanded ? 0 : store.openCount(forGroup: group.id))
            .contextMenu {
              Button("在此分组新建清单") { onNewList(group.id) }
              Button("重命名分组…") { onRenameGroup(group) }
              Divider()
              Button("解散分组") { store.ungroup(group.id) }
            }
            .dropDestination(for: String.self) { items, _ in
              _ = handleDropToGroup(items, groupID: group.id)
            }
          }
        }

        let ungrouped = store.lists.filter { $0.listGroupInfo == nil }
        ForEach(ungrouped) { list in
          listRow(list)
        }
        .dropDestination(for: String.self) { items, _ in
          _ = handleDropToUngrouped(items)
        }
      }
    }
    .listStyle(.sidebar)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      VStack(spacing: 0) {
        Divider()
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
    }
  }

  private func smartRow(_ target: TodoScope,
                        title: LocalizedStringKey,
                        symbol: String,
                        color: Color) -> some View {
    Label {
      Text(title)
    } icon: {
      Image(systemName: symbol)
        .foregroundStyle(color)
    }
    .badge(store.openCount(for: target, now: now))
    .tag(target)
  }

  private func listRow(_ list: YunleTodoRecord) -> some View {
    Label {
      Text(list.title)
        .lineLimit(1)
    } icon: {
      Image(systemName: "list.bullet")
        .foregroundStyle(Color.augmaAccent)
    }
    .badge(store.openCount(for: .list(list.id), now: now))
    .tag(TodoScope.list(list.id))
    .draggable(list.id.uuidString)
    .dropDestination(for: String.self) { items, _ in
      _ = handleDropToList(items, targetListID: list.id)
    }
    .contextMenu {
      Button("重命名清单…") { onRenameList(list) }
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
      Divider()
      Button("删除清单", role: .destructive) { onDeleteList(list) }
    }
  }

  private func handleDropToSmartView(_ items: [String], action: (UUID) -> Void) -> Bool {
    var handled = false
    for raw in items {
      guard let id = UUID(uuidString: raw), store.records[id]?.kind == .task else { continue }
      action(id)
      handled = true
    }
    return handled
  }

  private func handleDropToList(_ items: [String], targetListID: UUID?) -> Bool {
    var handled = false
    for raw in items {
      guard let id = UUID(uuidString: raw), store.records[id]?.kind == .task else { continue }
      store.moveTask(id, toList: targetListID)
      handled = true
    }
    return handled
  }

  private func handleDropToGroup(_ items: [String], groupID: String) -> Bool {
    var handled = false
    for raw in items {
      guard let id = UUID(uuidString: raw), store.records[id]?.kind == .list else { continue }
      store.assignList(id, toGroup: groupID)
      handled = true
    }
    return handled
  }

  private func handleDropToUngrouped(_ items: [String]) -> Bool {
    var handled = false
    for raw in items {
      guard let id = UUID(uuidString: raw), store.records[id]?.kind == .list else { continue }
      store.assignList(id, toGroup: nil)
      handled = true
    }
    return handled
  }
}

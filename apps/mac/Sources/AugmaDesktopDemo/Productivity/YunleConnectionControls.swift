import SwiftUI

struct TodoAccountAvatarView: View {
  let url: URL?
  var size: CGFloat = 18

  var body: some View {
    Group {
      if let url {
        AsyncImage(url: url) { phase in
          if case .success(let image) = phase {
            image
              .resizable()
              .scaledToFill()
              .clipShape(Circle())
          } else {
            fallback
          }
        }
      } else {
        fallback
      }
    }
    .frame(width: size, height: size)
  }

  private var fallback: some View {
    Image(systemName: "person.crop.circle")
      .resizable()
      .scaledToFit()
      .foregroundStyle(.secondary)
  }
}

struct YunleConnectionControls: View {
  @ObservedObject var store: YunleTodoStore
  var sending = false
  var body: some View {
    Group {
      Button(store.connected ? String(appLocalized: "切换云乐坊账号") : String(appLocalized: "登录云乐坊")) {
        Task { await store.signIn(switchAccount: store.connected) }
      }
      .disabled(store.working || sending)
      if let label = store.accountLabel {
        HStack(spacing: 6) {
          TodoAccountAvatarView(url: store.accountAvatarURL, size: 18)
          Text(label).fontWeight(.medium)
        }
        Picker("快速记录默认清单", selection: $store.selectedListID) {
          Text("收集箱").tag("")
          if !store.selectedListID.isEmpty, !store.lists.contains(where: { $0.id.uuidString.lowercased() == store.selectedListID }) {
            Text("原清单不可用").tag(store.selectedListID)
          }
          ForEach(store.lists) { Text($0.title).tag($0.id.uuidString.lowercased()) }
        }
        HStack {
          Button("刷新清单") { Task { await store.sync() } }
            .accessibilityIdentifier("capture-refresh-todo")
          Button("断开连接") { store.disconnect() }
        }
        .disabled(store.working || sending || store.syncing)
      }
      if store.working { ProgressView().controlSize(.small) }
      if let error = store.error { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
    }
    .task {
      store.restore()
      if store.connected {
        if !store.hasSynced { await store.sync() }
        await store.refreshProfileIfNeeded()
      }
    }
  }
}

struct YunleCaptureControls: View {
  @ObservedObject var store: YunleTodoStore
  let openTodos: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: NativePageLayout.itemSpacing) { controls }.fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 8) { controls }
    }
    .task { store.restore(); if store.connected, !store.hasSynced { await store.sync() } }
  }

  @ViewBuilder private var controls: some View {
    if store.connected {
      Picker("待办清单", selection: $store.selectedListID) {
        Text("收集箱").tag("")
        if !store.selectedListID.isEmpty, !store.lists.contains(where: { $0.id.uuidString.lowercased() == store.selectedListID }) {
          Text("原清单不可用").tag(store.selectedListID)
        }
        ForEach(store.lists) { Text($0.title).tag($0.id.uuidString.lowercased()) }
      }
      .accessibilityIdentifier("capture-todo-list")
    }
    Button(store.connected ? String(appLocalized: "打开云乐坊待办") : String(appLocalized: "连接云乐坊待办"),
           systemImage: "checklist", action: openTodos)
      .accessibilityIdentifier("capture-open-todo")
  }
}

import AppKit
import SwiftUI

struct TodoAboutView: View {
  @ObservedObject var store: YunleTodoStore
  var showsCloseButton: Bool = true
  let onDismiss: () -> Void
  @State private var copiedUID = false

  static var appVersionLabel: String? {
    guard let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
      return nil
    }
    let version = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !version.isEmpty else { return nil }
    return "Augma v\(version)"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      header
      infoCard
      shortcutsCard
      footer
    }
    .padding(18)
    .frame(width: 360)
    .task {
      if store.connected {
        await store.refreshProfileIfNeeded()
      }
    }
  }

  private var header: some View {
    HStack(spacing: 12) {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(
          LinearGradient(
            colors: [Color.augmaCyan.opacity(0.9), Color.blue.opacity(0.85)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .frame(width: 48, height: 48)
        .overlay {
          Image(systemName: "checklist")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white)
        }

      VStack(alignment: .leading, spacing: 2) {
        Text("云乐坊待办")
          .font(.headline)
        Text("Augma 原生待办客户端")
          .font(.subheadline)
          .foregroundStyle(.secondary)
        if let version = Self.appVersionLabel {
          Text(version)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }
      Spacer(minLength: 0)
    }
  }

  private var infoCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      infoRow(title: "网页版") {
        Button {
          NSWorkspace.shared.open(YunleTodoClient.web)
        } label: {
          HStack(spacing: 4) {
            Text(YunleTodoClient.web.host ?? "todo.yunle.fun")
              .font(.caption.weight(.medium))
            Image(systemName: "arrow.up.right")
              .font(.caption2)
          }
          .foregroundStyle(Color.augmaCyan)
        }
        .buttonStyle(.plain)
      }

      infoRow(title: "服务接口") {
        Text(YunleTodoClient.api.host ?? YunleTodoClient.api.absoluteString)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      infoRow(title: "当前账号") {
        if store.connected {
          HStack(spacing: 6) {
            TodoAccountAvatarView(url: store.accountAvatarURL, size: 16)
            Text(store.accountLabel ?? String(appLocalized: "未登录"))
              .font(.caption)
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
        } else {
          Text("未登录")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }

      if store.connected {
        if let uid = store.currentAccountUID, !uid.isEmpty {
          infoRow(title: "账号 ID") {
            HStack(spacing: 6) {
              Text(uid)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
              Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(uid, forType: .string)
                copiedUID = true
                Task { @MainActor in
                  try? await Task.sleep(for: .seconds(1.5))
                  copiedUID = false
                }
              } label: {
                Image(systemName: copiedUID ? "checkmark" : "doc.on.doc")
                  .font(.caption2)
                  .foregroundStyle(copiedUID ? Color.green : .secondary)
              }
              .buttonStyle(.borderless)
              .help("复制账号 ID")
              .accessibilityLabel("复制账号 ID")
            }
          }
        }

        infoRow(title: "数据概览") {
          Text(String(
            format: String(appLocalized: "%lld 条待办 · %lld 个清单"),
            store.openCount(for: .all, now: .now),
            store.lists.count
          ))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        }

        infoRow(title: "最近同步") {
          Text(syncSummaryText)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(12)
    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
  }

  private var syncSummaryText: String {
    if store.pendingCount > 0 {
      return String(format: String(appLocalized: "有 %lld 项待同步更改"), store.pendingCount)
    }
    if let synced = store.lastSyncedAt {
      return synced.formatted(
        Date.FormatStyle(date: .abbreviated, time: .shortened, locale: NativeLocalization.locale)
      )
    }
    return String(appLocalized: "尚未同步")
  }

  private var shortcutsCard: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("快捷键")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      VStack(spacing: 5) {
        shortcutRow(keys: "⌥⌘T", title: "打开云乐坊待办")
        shortcutRow(keys: "⌘N", title: "快速新建待办")
        shortcutRow(keys: "⌘1–5", title: "切换智能视图")
        shortcutRow(keys: "⌘R", title: "同步待办")
        shortcutRow(keys: "⌥⌘I", title: "显示或隐藏详情栏")
      }
      .padding(10)
      .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
  }

  private var footer: some View {
    HStack(spacing: 10) {
      Button("打开网页版", systemImage: "safari") {
        NSWorkspace.shared.open(YunleTodoClient.web)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Spacer()

      if showsCloseButton {
        Button("完成", action: onDismiss)
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func infoRow<Content: View>(title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer(minLength: 8)
      content()
    }
  }

  private func shortcutRow(keys: String, title: LocalizedStringKey) -> some View {
    HStack {
      Text(title)
        .font(.caption)
        .foregroundStyle(.primary)
      Spacer()
      Text(keys)
        .font(.caption2.monospaced())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
  }
}

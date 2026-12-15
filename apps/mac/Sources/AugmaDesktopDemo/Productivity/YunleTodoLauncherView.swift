import SwiftUI

struct YunleTodoLauncherView: View {
  @ObservedObject var bridge: YunleTodoBridge
  var onQuickAdd: (String) -> Bool
  @State private var draft = ""

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        HStack(spacing: 12) {
          Image(systemName: "checklist")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(.blue)
            .frame(width: 44, height: 44)
            .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

          VStack(alignment: .leading, spacing: 3) {
            Text("云乐坊待办")
              .font(.title3.weight(.semibold))
            Text(statusSubtitle)
              .font(.callout)
              .foregroundStyle(.secondary)
          }

          Spacer()

          Button {
            bridge.refreshStatus()
          } label: {
            Label("刷新", systemImage: "arrow.clockwise")
          }
          .buttonStyle(.borderless)
          .help("刷新待办角标状态")
          .accessibilityIdentifier("todo-launcher-refresh")
        }

        if bridge.isAppInstalled {
          HStack(spacing: 12) {
            metricChip(title: "我的一天", count: bridge.myDayOpenCount, tint: .blue)
            metricChip(title: "已逾期", count: bridge.overdueCount, tint: bridge.overdueCount > 0 ? .red : .secondary)
          }
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("快速添加到「我的一天」")
            .font(.subheadline.weight(.medium))
          HStack(spacing: 8) {
            TextField("输入一条新待办…", text: $draft)
              .textFieldStyle(.roundedBorder)
              .onSubmit(submitDraft)
              .accessibilityIdentifier("todo-launcher-quick-add")
            Button("添加", action: submitDraft)
              .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !bridge.isAppInstalled)
          }
          if !bridge.isAppInstalled {
            Text("检测到尚未安装独立「云待办（YunTodo）」桌面应用，可直接打开网页版使用。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        HStack(spacing: 10) {
          Button(bridge.isAppInstalled ? String(appLocalized: "打开云乐坊待办") : String(appLocalized: "打开网页版")) {
            bridge.openApp()
          }
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier("todo-launcher-open")

          if bridge.isAppInstalled {
            Button("打开网页版（todo.yunle.fun）") {
              bridge.openWeb()
            }
            .accessibilityIdentifier("todo-launcher-open-web")
          }
        }
      }
      .padding(24)
      .frame(maxWidth: 520, alignment: .leading)
    }
    .onAppear {
      bridge.refreshStatus()
    }
  }

  private var statusSubtitle: String {
    if !bridge.isAppInstalled {
      return String(appLocalized: "通过独立客户端或网页版管理全部清单与同步")
    }
    if bridge.badgeCount > 0 {
      return String(format: String(appLocalized: "当前共 %lld 条我的一天或逾期待办"), bridge.badgeCount)
    }
    return String(appLocalized: "已连接独立「云待办（YunTodo）」应用")
  }

  private func metricChip(title: LocalizedStringKey, count: Int, tint: Color) -> some View {
    HStack(spacing: 6) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(tint)
        .monospacedDigit()
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
  }

  private func submitDraft() {
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if onQuickAdd(trimmed) {
      draft = ""
    }
  }
}

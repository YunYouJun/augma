import AppKit
import SwiftUI

struct TodoAccountPopover: View {
  @ObservedObject var store: YunleTodoStore
  let label: String
  let onChooseBackup: () -> Void
  let onExportGroupConfiguration: () -> Void
  let onImportGroupConfiguration: () -> Void
  let onShowAbout: () -> Void
  let onDismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      Divider()

      VStack(alignment: .leading, spacing: 2) {
        PopoverMenuRow(
          title: String(appLocalized: "关联迁移附件…"),
          systemImage: "paperclip",
          disabled: store.working || store.migratingAttachments
        ) {
          performAndDismiss(onChooseBackup, deferAfterDismiss: true)
        }

        if store.migratingAttachments || store.pendingMigrationImageCount > 0 {
          if let progress = store.migrationUploadProgress {
            PopoverMenuRow(
              title: String(
                format: String(appLocalized: "正在上传迁移图片（%1$lld/%2$lld）…"),
                Int64(progress.completed),
                Int64(progress.total)
              ),
              systemImage: "icloud.and.arrow.up",
              disabled: true
            ) {}
          } else {
            PopoverMenuRow(
              title: String(
                format: String(appLocalized: "将迁移图片上传至云端（%lld）"),
                Int64(store.pendingMigrationImageCount)
              ),
              systemImage: "icloud.and.arrow.up",
              disabled: store.working || store.migratingAttachments
            ) {
              performAndDismiss {
                Task { _ = await store.migrateLocalAttachmentsToCloud() }
              }
            }
          }
        }

        PopoverMenuRow(
          title: String(appLocalized: "导出分组配置…"),
          systemImage: "square.and.arrow.up",
          disabled: store.working
        ) {
          performAndDismiss(onExportGroupConfiguration, deferAfterDismiss: true)
        }

        PopoverMenuRow(
          title: String(appLocalized: "导入分组配置…"),
          systemImage: "square.and.arrow.down.on.square",
          disabled: store.working
        ) {
          performAndDismiss(onImportGroupConfiguration, deferAfterDismiss: true)
        }

        PopoverMenuRow(
          title: String(appLocalized: "开启待办到点通知"),
          systemImage: "bell"
        ) {
          performAndDismiss {
            Task { await store.reminders.requestPermission() }
          }
        }
      }
      .padding(6)

      if store.microsoftStatus?.enabled != false {
        Divider()
        VStack(alignment: .leading, spacing: 2) {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("微软 To Do")
              .font(.caption.weight(.medium))
              .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(microsoftStatusSubtitle)
              .font(.caption2)
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }
          .padding(.horizontal, 8)
          .padding(.top, 2)
          .padding(.bottom, 4)

          if store.microsoftStatus?.connected == true {
            PopoverMenuRow(
              title: String(appLocalized: "同步微软 To Do 新增待办"),
              systemImage: "square.and.arrow.down",
              disabled: store.syncingMicrosoft || store.working
            ) {
              performAndDismiss {
                Task { await store.syncMicrosoftTodo() }
              }
            }
            PopoverMenuRow(
              title: String(appLocalized: "切换微软账号…"),
              systemImage: "person.crop.circle.badge.checkmark",
              disabled: store.syncingMicrosoft || store.working
            ) {
              performAndDismiss {
                Task { await store.connectMicrosoftTodo(switchAccount: true) }
              }
            }
            PopoverMenuRow(
              title: String(appLocalized: "解绑微软 To Do"),
              systemImage: "link.badge.minus",
              disabled: store.syncingMicrosoft || store.working
            ) {
              performAndDismiss {
                Task { await store.disconnectMicrosoftTodo() }
              }
            }
          } else {
            PopoverMenuRow(
              title: String(appLocalized: "连接微软 To Do…"),
              systemImage: "link.badge.plus",
              disabled: store.syncingMicrosoft || store.working
            ) {
              performAndDismiss {
                Task { await store.connectMicrosoftTodo() }
              }
            }
          }
        }
        .padding(6)
      }

      Divider()
      VStack(alignment: .leading, spacing: 2) {
        PopoverMenuRow(
          title: String(appLocalized: "打开网页版（todo.yunle.fun）"),
          systemImage: "globe"
        ) {
          performAndDismiss {
            NSWorkspace.shared.open(YunleTodoClient.web)
          }
        }
        PopoverMenuRow(
          title: String(appLocalized: "关于云乐坊待办…"),
          systemImage: "info.circle"
        ) {
          performAndDismiss(onShowAbout, deferAfterDismiss: true)
        }
      }
      .padding(6)

      Divider()
      VStack(alignment: .leading, spacing: 2) {
        PopoverMenuRow(
          title: String(appLocalized: "切换云乐坊账号"),
          systemImage: "arrow.left.arrow.right",
          disabled: store.working
        ) {
          performAndDismiss {
            Task { await store.signIn(switchAccount: true) }
          }
        }
        PopoverMenuRow(
          title: String(appLocalized: "断开连接"),
          systemImage: "rectangle.portrait.and.arrow.right",
          role: .destructive,
          disabled: store.working
        ) {
          performAndDismiss {
            store.disconnect()
          }
        }
      }
      .padding(6)
    }
    .frame(width: 256)
    .task {
      if store.attachmentQuota == nil {
        await store.refreshAttachmentQuota()
      }
      if store.microsoftStatus == nil {
        await store.refreshMicrosoftStatus()
      }
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        TodoAccountAvatarView(url: store.accountAvatarURL, size: 28)
        Text(label)
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 0)
      }

      if let quota = store.attachmentQuota {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("附件空间")
              .font(.caption)
              .foregroundStyle(.secondary)
            if quota.isOverQuota {
              Text("已超额")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.red.opacity(0.12), in: Capsule())
            }
            Spacer(minLength: 6)
            Text("\(quota.formattedUsedBytes) / \(quota.formattedQuotaBytes)")
              .font(.caption.monospacedDigit())
              .foregroundStyle(quotaTextColor(for: quota.usageLevel))
          }

          GeometryReader { proxy in
            let barColor = quotaBarColor(for: quota.usageLevel)
            ZStack(alignment: .leading) {
              Capsule()
                .fill(Color.primary.opacity(0.08))
              if quota.usedBytes > 0 || quota.isOverQuota {
                Capsule()
                  .fill(barColor)
                  .frame(width: min(proxy.size.width, max(4, proxy.size.width * quota.usageFraction)))
              }
            }
          }
          .frame(height: 4)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 12)
    .padding(.bottom, 10)
  }

  private var microsoftStatusSubtitle: String {
    if store.syncingMicrosoft {
      return String(appLocalized: "同步中…")
    }
    if store.microsoftStatus?.connected == true {
      if let raw = store.microsoftStatus?.lastSyncedAt,
         let date = Self.parseISO8601Date(raw) {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = Locale(identifier: NativeLocalization.language)
        let relative = formatter.localizedString(for: date, relativeTo: .now)
        return String(format: String(appLocalized: "上次同步 %@"), relative)
      }
      return String(appLocalized: "已绑定")
    }
    return String(appLocalized: "未绑定")
  }

  private static func parseISO8601Date(_ raw: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: raw) {
      return date
    }
    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    return standard.date(from: raw)
  }

  private func quotaTextColor(for level: TodoAttachmentQuota.UsageLevel) -> Color {
    switch level {
    case .normal: .secondary
    case .high: .orange
    case .exceeded: .red
    }
  }

  private func quotaBarColor(for level: TodoAttachmentQuota.UsageLevel) -> Color {
    switch level {
    case .normal: .accentColor.opacity(0.85)
    case .high: .orange
    case .exceeded: .red
    }
  }

  private func performAndDismiss(_ action: @escaping () -> Void, deferAfterDismiss: Bool = false) {
    onDismiss()
    if deferAfterDismiss {
      DispatchQueue.main.async {
        action()
      }
    } else {
      action()
    }
  }
}

private struct PopoverMenuRow: View {
  let title: String
  let systemImage: String
  var role: ButtonRole? = nil
  var disabled: Bool = false
  let action: () -> Void

  @State private var isHovered = false

  private var isDestructive: Bool { role == .destructive }

  private var foregroundColor: Color {
    if disabled {
      return isDestructive ? .red.opacity(0.4) : .secondary.opacity(0.55)
    }
    if isDestructive {
      return .red
    }
    return .primary
  }

  private var iconColor: Color {
    if disabled {
      return isDestructive ? .red.opacity(0.4) : .secondary.opacity(0.55)
    }
    if isDestructive {
      return .red
    }
    return .secondary
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: systemImage)
          .font(.system(size: 13))
          .foregroundStyle(iconColor)
          .frame(width: 16, alignment: .center)
        Text(title)
          .font(.system(size: 13))
          .foregroundStyle(foregroundColor)
          .lineLimit(1)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
      .background {
        if isHovered && !disabled {
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isDestructive ? Color.red.opacity(0.10) : Color.primary.opacity(0.07))
        }
      }
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .onHover { hovering in
      isHovered = hovering
    }
  }
}

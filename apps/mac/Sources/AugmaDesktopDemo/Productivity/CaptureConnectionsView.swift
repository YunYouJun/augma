import SwiftUI

struct CaptureConnectionsView: View {
  @ObservedObject var captures: QuickCaptureStore

  var body: some View {
    Form {
      Section("macOS 备忘录") {
        Text("笔记保存到备忘录的默认账户和默认文件夹。首次发送时，macOS 会请求自动化权限。")
          .font(.callout).foregroundStyle(.secondary)
        Button("打开备忘录") { captures.openDestination(.appleNotes) }
      }
      Section("云乐坊待办") {
        Text(
          captures.todoBridge.isAppInstalled
            ? "已检测到独立的「云乐坊待办」桌面应用，快速记录将直接投递并同步。"
            : "快速记录通过独立的「云乐坊待办」桌面应用写入与同步（暂未检测到桌面端，可直接打开网页版）。"
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        HStack(spacing: NativePageLayout.itemSpacing) {
          Button("打开云乐坊待办") { captures.openDestination(.yunleTodo) }
          Button("打开网页版（todo.yunle.fun）") { captures.todoBridge.openWeb() }
        }
      }
    }
    .formStyle(.grouped)
    .controlSize(.regular)
  }
}

struct CaptureFeedbackView: View {
  @ObservedObject var captures: QuickCaptureStore
  var body: some View {
    if let message = captures.message {
      HStack(alignment: .firstTextBaseline, spacing: NativePageLayout.itemSpacing) {
        Text(message).font(.callout).textSelection(.enabled)
        Spacer()
        if let receipt = captures.receipt {
          Button("打开") { captures.openDestination(receipt.destination) }
            .fixedSize(horizontal: true, vertical: false)
        }
      }
    }
  }
}

struct CaptureDeliveryControls: View {
  let note: QuickNote
  @ObservedObject var captures: QuickCaptureStore
  @State private var confirmingRetry = false
  @State private var legacyTarget: CaptureDestination?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let delivery = note.delivery {
        Text(delivery.destination.title).font(.caption).foregroundStyle(.secondary)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: NativePageLayout.itemSpacing) { deliveryActions(delivery) }
            .fixedSize(horizontal: true, vertical: false)
          VStack(alignment: .leading, spacing: 8) { deliveryActions(delivery) }
        }
        if let error = delivery.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
      } else {
        HStack(spacing: NativePageLayout.itemSpacing) {
          Text("历史本地记录").font(.caption).foregroundStyle(.secondary)
          Menu("转存到") {
            ForEach(CaptureDestination.allCases, id: \.self) { target in
              Button(target.title) { captures.send(note.id, destination: target) }
            }
          }
        }
      }
    }
    .controlSize(.small)
    .disabled(captures.active.contains(note.id))
    .confirmationDialog("确认目标应用中没有这条记录？", isPresented: $confirmingRetry) {
      Button("确认未创建，重新发送") {
        if let legacyTarget { captures.retargetAndSend(note.id, destination: legacyTarget) }
        else { captures.send(note.id, confirmedAbsent: true) }
        legacyTarget = nil
      }
      Button("取消", role: .cancel) { legacyTarget = nil }
    } message: {
      Text("上次发送可能已经成功。请先检查原发送目标，确认需要转存再继续。")
    }
  }

  @ViewBuilder private func deliveryActions(_ delivery: CaptureDelivery) -> some View {
    if delivery.destination == .microsoftToDo {
      Menu("转存旧记录") {
        ForEach(CaptureDestination.allCases, id: \.self) { target in
          Button(target.title) { legacyTarget = target; confirmingRetry = true }
        }
      }
    } else if delivery.status == .sending {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("正在发送…").font(.caption)
      }
    } else if delivery.status == .uncertain, delivery.destination == .yunleTodo {
      Button("重试同一条待办") { captures.send(note.id) }
    } else if delivery.status == .uncertain {
      Button("检查目标应用") { captures.openDestination(delivery.destination) }
      Button("确认未创建后重试") { confirmingRetry = true }
    } else {
      Button("重试发送") { captures.send(note.id) }
      Menu("改用当前目标重试") {
        ForEach(CaptureDestination.allCases, id: \.self) { target in
          Button(target.title) { captures.retargetAndSend(note.id, destination: target) }
        }
      }
    }
  }
}

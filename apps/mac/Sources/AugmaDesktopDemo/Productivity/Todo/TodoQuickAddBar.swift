import SwiftUI

struct TodoQuickAddBar: View {
  let scope: TodoScope
  let lists: [YunleTodoRecord]
  let now: Date
  var isFocused: FocusState<Bool>.Binding
  let onCreate: (_ title: String, _ listID: UUID?, _ important: Bool, _ dueDate: Date?, _ reminderDate: Date?, _ inMyDay: Bool) -> Bool

  @State private var title = ""
  @State private var dueDate: Date?
  @State private var reminderDate: Date?
  @State private var important = false
  @State private var overrideListID: UUID?
  @State private var choosingList = false

  private var effectiveImportant: Bool {
    important || scope == .important
  }

  private var effectiveInMyDay: Bool {
    scope == .myDay
  }

  private var effectiveDueDate: Date? {
    dueDate ?? (scope == .planned ? now : nil)
  }

  private var effectiveListID: UUID? {
    overrideListID ?? scope.targetListID
  }

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "plus.circle.fill")
        .font(.system(size: 18))
        .foregroundStyle(Color.augmaCyan)

      TextField("添加待办…", text: $title)
        .textFieldStyle(.plain)
        .focused(isFocused)
        .onSubmit { submit() }
        .accessibilityIdentifier("todo-quick-add-input")

      if isFocused.wrappedValue || !title.isEmpty || dueDate != nil || reminderDate != nil || important || overrideListID != nil {
        HStack(spacing: 6) {
          Menu {
            Button("今天") { dueDate = .now }
            Button("明天") { dueDate = Calendar.current.date(byAdding: .day, value: 1, to: .now) }
            Button("下周") { dueDate = Calendar.current.date(byAdding: .day, value: 7, to: .now) }
            if effectiveDueDate != nil {
              Divider()
              Button("移除截止时间") { dueDate = nil }
            }
          } label: {
            HStack(spacing: 3) {
              Image(systemName: "calendar")
              if let due = effectiveDueDate {
                Text(TodoDateCoding.formatDueDate(due, now: now))
                  .font(.caption)
              }
            }
            .foregroundStyle(effectiveDueDate != nil ? Color.augmaUpload : .secondary)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help("设置截止日期")

          Menu {
            Button("1 小时后") { reminderDate = Date.now.addingTimeInterval(3600) }
            Button("明天 09:00") {
              let clock = Date.now
              let cal = Calendar.current
              let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: clock)) ?? clock.addingTimeInterval(86400)
              reminderDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow, matchingPolicy: .nextTime, repeatedTimePolicy: .first)
            }
            if reminderDate != nil {
              Divider()
              Button("清除提醒") { reminderDate = nil }
            }
          } label: {
            Image(systemName: reminderDate != nil ? "bell.fill" : "bell")
              .foregroundStyle(reminderDate != nil ? Color.augmaUpload : .secondary)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help("提醒我")

          Button {
            important.toggle()
          } label: {
            Image(systemName: effectiveImportant ? "star.fill" : "star")
              .foregroundStyle(effectiveImportant ? Color.augmaAccent : .secondary)
          }
          .buttonStyle(.borderless)
          .help("标记为重要")

          if scope.isCrossList {
            Menu {
              Button("收件箱") { overrideListID = nil }
              if !lists.isEmpty { Divider() }
              ForEach(lists) { list in
                Button(list.title) { overrideListID = list.id }
              }
            } label: {
              Image(systemName: effectiveListID == nil ? "tray" : "list.bullet")
                .foregroundStyle(effectiveListID != nil ? Color.augmaAccent : .secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("选择所属清单")
          }

          if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button(action: submit) {
              Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.augmaAccent)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("创建待办")
          }
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
    .onChange(of: scope) { _, _ in
      dueDate = nil
      reminderDate = nil
      important = false
      overrideListID = nil
    }
  }

  private func submit() {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return }
    let created = onCreate(clean, effectiveListID, effectiveImportant, effectiveDueDate, reminderDate, effectiveInMyDay)
    guard created else { return }
    title = ""
    dueDate = nil
    reminderDate = nil
    important = false
  }
}

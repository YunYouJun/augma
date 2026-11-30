import SwiftUI

struct TodoSuggestionsPopover: View {
  @ObservedObject var store: YunleTodoStore
  let now: Date

  var body: some View {
    let suggestions = store.myDaySuggestions(now: now)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label("建议", systemImage: "lightbulb")
          .font(.headline)
        Spacer()
        Text("挑几项加入「我的一天」")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 14)
      .padding(.top, 12)

      Divider()

      if suggestions.isEmpty {
        ContentUnavailableView("暂无任务建议", systemImage: "sun.max", description: Text("待办已就绪，需要时再回来查看。"))
          .frame(height: 220)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            if !suggestions.yesterdayMyDay.isEmpty {
              suggestionGroup("昨天未完成", items: suggestions.yesterdayMyDay)
            }
            if !suggestions.dueOrOverdue.isEmpty {
              suggestionGroup("今日到期与逾期", items: suggestions.dueOrOverdue)
            }
            if !suggestions.recentOrImportant.isEmpty {
              suggestionGroup("近期与重要", items: suggestions.recentOrImportant)
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
        }
        .frame(maxHeight: 340)
      }
    }
    .frame(width: 340)
    .padding(.bottom, 10)
  }

  @ViewBuilder
  private func suggestionGroup(_ title: LocalizedStringKey, items: [YunleTodoRecord]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      ForEach(items) { task in
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text(task.title).lineLimit(1)
            HStack(spacing: 6) {
              Text(store.listTitle(for: task.listID))
              if let due = task.dueDate() {
                Text(TodoDateCoding.formatDueDate(due, now: now))
                  .foregroundStyle(task.isOverdue(now: now) ? Color.augmaCritical : .secondary)
              }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
          }
          Spacer()
          Button {
            store.addToMyDay(task.id, now: now)
          } label: {
            Image(systemName: "plus.circle.fill")
              .font(.system(size: 16))
              .foregroundStyle(Color.augmaCyan)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("添加到「我的一天」")
        }
        .padding(.vertical, 4)
      }
    }
  }
}

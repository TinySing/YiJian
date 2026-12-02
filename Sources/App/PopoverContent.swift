// PopoverContent.swift — 菜单栏 Popover 摘要面板内容
//
// B3 约束：MVP 摘要面板不含输入框（不抢键盘焦点）。
// 新建待办走独立窗口（AppDelegate.showAddTodoWindow），不在 Popover 内输入。
//
// 内容（PRD §3.4，step 2 范围）：
// - 标题
// - 今日待办列表（只读 + 完成勾选，无输入框）
// - 「+ 新建待办」按钮 → 打开独立窗口
// - 数据目录路径（step 1 保留）
// - 通知授权状态
// - 退出

import SwiftUI

struct PopoverContent: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject var todoStore: TodoStore
    @EnvironmentObject var quotaStore: QuotaStore

    private var appDelegate: AppDelegate? {
        NSApp.delegate as? AppDelegate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 标题
            HStack {
                Text("一见")
                    .font(.headline)
                Spacer()
            }

            Divider()

            // 额度摘要
            QuotaPopoverSummary(store: quotaStore)

            Divider()

            // 定时任务摘要
            if let scheduler = appDelegate?.schedulerStore {
                SchedulerPanelCard(store: scheduler)
            }

            Divider()

            // 顶部操作行：显示悬浮窗 + 设置
            HStack {
                Button {
                    appDelegate?.windowManager.showFloatPanel()
                    appDelegate?.windowManager.floatVisible = true
                } label: {
                    Label("悬浮窗", systemImage: "macwindow")
                }
                .buttonStyle(.bordered)
                .font(.caption)

                Spacer()

                Button {
                    appDelegate?.windowManager.showSettingsWindow()
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .font(.caption)
            }

            Divider()

            // 今日待办
            VStack(alignment: .leading, spacing: 4) {
                Text("今日待办")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if todoStore.todayTodos.isEmpty {
                    Text("今天没有待办")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(todoStore.todayTodos) { todo in
                        TodoRow(todo: todo) {
                            todoStore.toggleComplete(todo.id)
                        }
                    }
                }
            }

            // 新建待办按钮
            Button {
                if let appDelegate = NSApp.delegate as? AppDelegate {
                    appDelegate.showAddTodoWindow()
                }
            } label: {
                Label("新建待办", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Divider()

            // 数据目录（step 1 保留）
            VStack(alignment: .leading, spacing: 2) {
                Text("数据目录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(model.dataDirectoryPath)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Divider()

            // 退出
            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(12)
        .frame(width: 256) // 留给 popover contentSize 280 含 padding
    }
}

/// 待办行：完成勾选 + 标题 + 时间。过期未完成标红。
struct TodoRow: View {
    let todo: Todo
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggle) {
                Image(systemName: todo.completed ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(todo.completed ? .green : .secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 0) {
                Text(todo.title)
                    .font(.caption)
                    .strikethrough(todo.completed)
                    .foregroundStyle(todo.completed ? .secondary : .primary)

                Text(timeText)
                    .font(.caption2)
                    .foregroundStyle(isOverdue ? .red : .secondary)
            }

            Spacer()
        }
        .padding(.vertical, 2)
    }

    private var timeText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: todo.dueDate)
    }

    private var isOverdue: Bool {
        !todo.completed && todo.dueDate <= Date()
    }
}

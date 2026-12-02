// TodoStore.swift — 待办数据模型（循环待办 + 提前提醒 + 间隔反复提醒）+ 持久化
//
// 数据文件：~/Library/Application Support/YiJian/todos.json（schemaVersion = 2）
// 强提醒弹窗由 ReminderManager 单一精准 Timer 驱动（0 后台轮询，不依赖系统通知权限）。

import Foundation
import Combine

// MARK: - 循环规则

enum TodoRecurrence: Codable, Hashable, Equatable {
    case none
    case daily
    case weekdays                 // 周一至周五
    case weekends                 // 周六、周日
    case weekly(weekdays: [Int])  // Calendar weekday: 1=日, 2=一 ... 7=六

    var isRecurring: Bool {
        if case .none = self { return false }
        return true
    }

    var shortLabel: String {
        switch self {
        case .none:     return "不重复"
        case .daily:    return "每天"
        case .weekdays: return "工作日"
        case .weekends: return "周末"
        case .weekly(let days):
            let ordered = Self.sortedMonFirst(days)
            if ordered.isEmpty { return "每周" }
            if ordered == [2, 3, 4, 5, 6] { return "工作日" }
            if ordered == [7, 1] { return "周末" }
            if ordered.count == 7 { return "每天" }
            return "每周" + ordered.map(Self.weekdayShortName).joined(separator: "、")
        }
    }

    /// 计算严格晚于 `reference` 的下一次循环到期时刻（保留原 dueDate 的时分）
    func nextDueDate(from dueDate: Date, after reference: Date = Date()) -> Date? {
        guard isRecurring else { return nil }
        let cal = Calendar.current
        let timeComps = cal.dateComponents([.hour, .minute], from: dueDate)
        let hour = timeComps.hour ?? 9
        let minute = timeComps.minute ?? 0

        let allowedWeekdays: Set<Int>
        switch self {
        case .none:
            return nil
        case .daily:
            allowedWeekdays = [1, 2, 3, 4, 5, 6, 7]
        case .weekdays:
            allowedWeekdays = [2, 3, 4, 5, 6]
        case .weekends:
            allowedWeekdays = [1, 7]
        case .weekly(let days):
            allowedWeekdays = days.isEmpty ? [cal.component(.weekday, from: dueDate)] : Set(days)
        }

        // 从 max(reference, dueDate) 的下一天起逐日查找（最多 8 天必命中）
        let baseline = max(reference, dueDate)
        let startDay = cal.startOfDay(for: baseline)
        for offset in 0...8 {
            guard let day = cal.date(byAdding: .day, value: offset, to: startDay),
                  let candidate = cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) else {
                continue
            }
            let wd = cal.component(.weekday, from: candidate)
            if allowedWeekdays.contains(wd) && candidate > baseline {
                return candidate
            }
        }
        return nil
    }

    static func weekdayShortName(_ w: Int) -> String {
        switch w {
        case 1: return "日"
        case 2: return "一"
        case 3: return "二"
        case 4: return "三"
        case 5: return "四"
        case 6: return "五"
        case 7: return "六"
        default: return "?"
        }
    }

    /// 按周一到周日顺序排列（2,3,4,5,6,7,1）
    static func sortedMonFirst(_ days: [Int]) -> [Int] {
        let order = [2, 3, 4, 5, 6, 7, 1]
        let set = Set(days)
        return order.filter { set.contains($0) }
    }
}

// MARK: - 数据模型

struct Todo: Codable, Identifiable, Hashable {
    let id: UUID
    var title: String
    var note: String?
    var dueDate: Date                 // 精确到分钟（秒固定 0）
    var completed: Bool
    var completedAt: Date?
    var createdAt: Date
    var recurrence: TodoRecurrence    // 循环规则
    var leadMinutes: Int              // 提前提醒分钟（0 = 准点）
    var repeatIntervalMinutes: Int    // 间隔反复提醒分钟（0 = 仅提醒一次）
    var nextReminderAt: Date?         // 下一次置顶弹窗提醒时刻（nil = 本周期无需再弹）
    var reminderDismissed: Bool       // 本周期是否已点「不再提醒」

    var reminderSummary: String? {
        var parts: [String] = []
        if leadMinutes > 0 {
            parts.append(leadMinutes >= 60 ? "提前\(leadMinutes / 60)小时" : "提前\(leadMinutes)分")
        }
        if repeatIntervalMinutes > 0 {
            parts.append("每\(repeatIntervalMinutes)分提醒")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// todos.json 的文件结构（v2：含循环与强提醒配置）
struct TodoStoreData: Codable {
    var schemaVersion: Int
    var todos: [Todo]
}

// MARK: - Store

@MainActor
final class TodoStore: ObservableObject {

    @Published private(set) var todos: [Todo] = []

    private let file = JSONFile<TodoStoreData>("todos.json")

    init() {
        todos = file.load(default: TodoStoreData(schemaVersion: 2, todos: [])) { $0.schemaVersion == 2 }.todos
    }

    private func save() {
        file.save(TodoStoreData(schemaVersion: 2, todos: todos))
    }

    /// 跨午夜 / 睡眠唤醒时主动触发视图重算 `todayTodos`（不写盘，0 轮询）
    func notifyDayChanged() {
        objectWillChange.send()
    }

    // MARK: - CRUD

    /// 新增待办（支持循环规则 + 提前提醒 + 间隔反复提醒）
    @discardableResult
    func add(
        title: String,
        dueDate: Date,
        note: String? = nil,
        recurrence: TodoRecurrence = .none,
        leadMinutes: Int = 0,
        repeatIntervalMinutes: Int = 0
    ) -> Todo {
        let flooredDue = floorToMinute(dueDate)
        let firstReminder = computeInitialReminderDate(dueDate: flooredDue, leadMinutes: leadMinutes)
        let todo = Todo(
            id: UUID(),
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? note?.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            dueDate: flooredDue,
            completed: false,
            completedAt: nil,
            createdAt: Date(),
            recurrence: recurrence,
            leadMinutes: max(0, leadMinutes),
            repeatIntervalMinutes: max(0, repeatIntervalMinutes),
            nextReminderAt: firstReminder,
            reminderDismissed: false
        )
        todos.append(todo)
        save()
        return todo
    }

    /// 更新待办
    func update(
        _ id: UUID,
        title: String,
        dueDate: Date,
        note: String?,
        recurrence: TodoRecurrence? = nil,
        leadMinutes: Int? = nil,
        repeatIntervalMinutes: Int? = nil
    ) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        let flooredDue = floorToMinute(dueDate)
        todos[idx].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        todos[idx].dueDate = flooredDue
        todos[idx].note = note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? note?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if let recurrence { todos[idx].recurrence = recurrence }
        if let leadMinutes { todos[idx].leadMinutes = max(0, leadMinutes) }
        if let repeatIntervalMinutes { todos[idx].repeatIntervalMinutes = max(0, repeatIntervalMinutes) }

        if !todos[idx].completed {
            todos[idx].reminderDismissed = false
            todos[idx].nextReminderAt = computeInitialReminderDate(
                dueDate: flooredDue,
                leadMinutes: todos[idx].leadMinutes
            )
        }
        save()
    }

    /// 删除待办
    func delete(_ id: UUID) {
        todos.removeAll { $0.id == id }
        save()
    }

    /// 清理所有已完成待办
    func clearCompleted() {
        guard todos.contains(where: { $0.completed }) else { return }
        todos.removeAll { $0.completed }
        save()
    }

    /// 标记完成/未完成（循环待办完成时自动推进到下一个周期）
    func toggleComplete(_ id: UUID) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        if !todos[idx].completed && todos[idx].recurrence.isRecurring {
            advanceRecurringCycle(at: idx, markCompletedAt: true)
            return
        }

        todos[idx].completed.toggle()
        todos[idx].completedAt = todos[idx].completed ? Date() : nil
        if todos[idx].completed {
            todos[idx].nextReminderAt = nil
            todos[idx].reminderDismissed = true
        } else {
            todos[idx].reminderDismissed = false
            todos[idx].nextReminderAt = computeInitialReminderDate(
                dueDate: todos[idx].dueDate,
                leadMinutes: todos[idx].leadMinutes
            )
        }
        save()
    }

    // MARK: - 提醒弹窗交互操作

    /// 弹窗触发时记录：若配置了间隔反复提醒，自动预约 N 分钟后的下一次追提醒；否则置空等待用户操作
    func markReminderFired(_ id: UUID) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        guard !todos[idx].completed, !todos[idx].reminderDismissed else { return }
        if todos[idx].repeatIntervalMinutes > 0 {
            todos[idx].nextReminderAt = Date().addingTimeInterval(TimeInterval(todos[idx].repeatIntervalMinutes * 60))
        } else {
            todos[idx].nextReminderAt = nil
        }
        save()
    }

    /// 弹窗点「稍后提醒」：延迟 minutes 分钟后继续弹
    func snoozeReminder(_ id: UUID, minutes: Int) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        let safeMins = max(1, minutes)
        todos[idx].reminderDismissed = false
        todos[idx].nextReminderAt = Date().addingTimeInterval(TimeInterval(safeMins * 60))
        save()
    }

    /// 弹窗点「不再提醒」：
    /// - 一次性待办：停止继续弹窗（保留在列表里等待完成）
    /// - 循环待办：结束本次周期，自动推进到下一次循环日期重新待命
    func dismissReminder(_ id: UUID) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        if todos[idx].recurrence.isRecurring {
            advanceRecurringCycle(at: idx, markCompletedAt: false)
        } else {
            todos[idx].reminderDismissed = true
            todos[idx].nextReminderAt = nil
            save()
        }
    }

    /// 弹窗点「已完成」
    func completeFromReminder(_ id: UUID) {
        guard let idx = todos.firstIndex(where: { $0.id == id }) else { return }
        if todos[idx].recurrence.isRecurring {
            advanceRecurringCycle(at: idx, markCompletedAt: true)
        } else {
            todos[idx].completed = true
            todos[idx].completedAt = Date()
            todos[idx].reminderDismissed = true
            todos[idx].nextReminderAt = nil
            save()
        }
    }

    /// 循环待办推进到下一个触发周期
    private func advanceRecurringCycle(at idx: Int, markCompletedAt: Bool) {
        let current = todos[idx]
        if let nextDue = current.recurrence.nextDueDate(from: current.dueDate, after: Date()) {
            todos[idx].dueDate = floorToMinute(nextDue)
            todos[idx].completed = false
            if markCompletedAt { todos[idx].completedAt = Date() }
            todos[idx].reminderDismissed = false
            todos[idx].nextReminderAt = computeInitialReminderDate(
                dueDate: todos[idx].dueDate,
                leadMinutes: todos[idx].leadMinutes
            )
        } else {
            todos[idx].completed = true
            todos[idx].completedAt = Date()
            todos[idx].reminderDismissed = true
            todos[idx].nextReminderAt = nil
        }
        save()
    }

    private func computeInitialReminderDate(dueDate: Date, leadMinutes: Int) -> Date? {
        let now = Date()
        let firstFire = dueDate.addingTimeInterval(-TimeInterval(max(0, leadMinutes) * 60))
        if firstFire > now {
            return firstFire
        }
        // 已过提前提醒点但尚未到原定 dueDate：立即在 2 秒后或原定 dueDate 提醒
        if dueDate > now {
            return dueDate
        }
        return nil
    }

    // MARK: - 查询

    /// 按时间排序（未完成在前，已完成在后；同组按 dueDate 升序）
    var sortedTodos: [Todo] {
        todos.sorted { a, b in
            if a.completed != b.completed { return !a.completed }
            return a.dueDate < b.dueDate
        }
    }

    /// 今日待办
    var todayTodos: [Todo] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard let tomorrow = cal.date(byAdding: .day, value: 1, to: today) else { return [] }
        return sortedTodos.filter { $0.dueDate >= today && $0.dueDate < tomorrow }
    }

    /// 到期未完成
    var overdueTodos: [Todo] {
        todos.filter { !$0.completed && $0.dueDate <= Date() }
    }

    private func floorToMinute(_ date: Date) -> Date {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return cal.date(from: comps) ?? date
    }
}

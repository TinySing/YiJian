// SchedulerModels.swift — 定时任务数据模型（v2：支持每天 / 工作日 / 每周多选 / 每 N 分钟）

import Foundation

// MARK: - 触发规则

enum ScheduleTrigger: Codable, Equatable, Identifiable {
    case daily(hour: Int, minute: Int)
    case weekdays(hour: Int, minute: Int)
    case weekly(weekdays: [Int], hour: Int, minute: Int)  // Calendar weekday: 1=日, 2=一...7=六
    case interval(minutes: Int)
    case appLaunch

    var id: String { displayText }

    var displayText: String {
        switch self {
        case .appLaunch:
            return "应用启动时"
        case .daily(let h, let m):
            return "每天 \(String(format: "%02d:%02d", h, m))"
        case .weekdays(let h, let m):
            return "工作日 \(String(format: "%02d:%02d", h, m))"
        case .weekly(let days, let h, let m):
            let ordered = TodoRecurrence.sortedMonFirst(days)
            let dayText = ordered.isEmpty ? "一" : ordered.map(TodoRecurrence.weekdayShortName).joined(separator: "、")
            return "每周\(dayText) \(String(format: "%02d:%02d", h, m))"
        case .interval(let mins):
            if mins % 60 == 0 && mins > 0 {
                return "每 \(mins / 60) 小时"
            }
            return "每 \(mins) 分钟"
        }
    }

    /// 计算严格晚于 `now` 的下一次触发时刻
    func nextFireDate(after now: Date, baseline: Date? = nil) -> Date? {
        let cal = Calendar.current
        switch self {
        case .appLaunch:
            return nil
        case .daily(let h, let m):
            let comps = DateComponents(hour: h, minute: m, second: 0)
            return cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime)

        case .weekdays(let h, let m):
            return nextMatchingWeekdays([2, 3, 4, 5, 6], hour: h, minute: m, after: now, cal: cal)

        case .weekly(let days, let h, let m):
            let set = Set(days.isEmpty ? [2] : days)
            return nextMatchingWeekdays(set, hour: h, minute: m, after: now, cal: cal)

        case .interval(let mins):
            guard mins > 0 else { return nil }
            let step = TimeInterval(mins * 60)
            if let base = baseline {
                let elapsed = now.timeIntervalSince(base)
                if elapsed < 0 { return base.addingTimeInterval(step) }
                let periods = floor(elapsed / step) + 1
                return base.addingTimeInterval(periods * step)
            }
            return now.addingTimeInterval(step)
        }
    }

    private func nextMatchingWeekdays(_ allowed: Set<Int>, hour: Int, minute: Int, after now: Date, cal: Calendar) -> Date? {
        let startDay = cal.startOfDay(for: now)
        for offset in 0...8 {
            guard let day = cal.date(byAdding: .day, value: offset, to: startDay),
                  let candidate = cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) else {
                continue
            }
            let wd = cal.component(.weekday, from: candidate)
            if allowed.contains(wd) && candidate > now {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - 动作

enum ScheduleAction: Codable, Equatable {
    /// 跑本地命令（shell）
    case runCommand(String)
    /// 右上角最高层级置顶弹窗提醒
    case remind(String)
}

// MARK: - 执行结果

struct ScheduleRunResult: Codable, Identifiable {
    let id: UUID
    let scheduleId: UUID
    let timestamp: Date
    let success: Bool
    let output: String
    let exitCode: Int?
}

// MARK: - 定时任务

struct Schedule: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var trigger: ScheduleTrigger
    var action: ScheduleAction
    var enabled: Bool
    var createdAt: Date
    var updatedAt: Date
    var lastRun: Date?
}

// MARK: - schedules.json & run_results.json 结构（v2）

struct SchedulesData: Codable {
    var schemaVersion: Int
    var schedules: [Schedule]
}

struct RunResultsData: Codable {
    var schemaVersion: Int
    var results: [ScheduleRunResult]
}

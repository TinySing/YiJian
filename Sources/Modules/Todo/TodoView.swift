// TodoView.swift — 待办视图（与定时任务统一的深色玻璃分组卡片 + 等宽分段条 + 图形日历/网格时钟 + 支持新建与编辑）

import AppKit
import SwiftUI

// MARK: - 通用深色玻璃按钮样式

struct AccentPillButtonStyle: ButtonStyle {
    var colors: [Color] = [Color(hex: 0x6C63FF), Color(hex: 0x3EC8FF)]
    var isDisabled: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.white.opacity(isDisabled ? 0.55 : 0.98))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                LinearGradient(
                    colors: isDisabled
                        ? [Color.white.opacity(0.10), Color.white.opacity(0.08)]
                        : colors.map { $0.opacity(configuration.isPressed ? 0.72 : 0.92) },
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(isDisabled ? 0.08 : 0.24), lineWidth: 0.75)
            )
            .scaleEffect(configuration.isPressed && !isDisabled ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct GhostPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(SoftPalette.textPrimary.opacity(configuration.isPressed ? 0.7 : 0.9))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color.white.opacity(configuration.isPressed ? 0.14 : 0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .stroke(Color.white.opacity(0.13), lineWidth: 0.75)
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 统一深色玻璃单选/快捷胶囊芯片
struct GlassOptionChip: View {
    let title: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : SoftPalette.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    active
                        ? AnyShapeStyle(
                            LinearGradient(
                                colors: [Color(hex: 0x7A5FFF).opacity(0.65), Color(hex: 0x4DD0FF).opacity(0.38)],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        : AnyShapeStyle(Color.white.opacity(0.06))
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(active ? 0.32 : 0.10), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
    }
}

/// 等宽全宽深色玻璃分段条（与定时任务编辑器同款高级控件）
struct GlassSegmentedBar<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.0) { value, label in
                let selected = selection == value
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = value
                    }
                } label: {
                    Text(label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : SoftPalette.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            selected
                                ? AnyShapeStyle(
                                    LinearGradient(
                                        colors: [Color(hex: 0x7A5FFF).opacity(0.68), Color(hex: 0x4DD0FF).opacity(0.42)],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                )
                                : AnyShapeStyle(Color.clear)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.75)
        )
    }
}

/// 周一 ~ 周日圆形多选条（待办循环 & 定时任务共用）
struct WeekdayCircleSelector: View {
    @Binding var selectedDays: Set<Int>

    private static let orderedDays: [(Int, String)] = [
        (2, "一"), (3, "二"), (4, "三"), (5, "四"), (6, "五"), (7, "六"), (1, "日")
    ]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.orderedDays, id: \.0) { day, label in
                let active = selectedDays.contains(day)
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        if active {
                            if selectedDays.count > 1 {
                                selectedDays.remove(day)
                            }
                        } else {
                            selectedDays.insert(day)
                        }
                    }
                } label: {
                    Text(label)
                        .font(.system(size: 11.5, weight: active ? .bold : .medium))
                        .foregroundStyle(active ? Color.white : SoftPalette.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(
                            active
                                ? AnyShapeStyle(
                                    LinearGradient(
                                        colors: [Color(hex: 0x7A5FFF).opacity(0.75), Color(hex: 0x4DD0FF).opacity(0.48)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing
                                    )
                                )
                                : AnyShapeStyle(Color.white.opacity(0.06))
                        )
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(active ? 0.35 : 0.11), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - 自定义深色玻璃日期选择按钮（点击弹出图形日历）+ 时/分网格秒选器

struct GlassDateButton: View {
    @Binding var date: Date
    @State private var showCalendar = false

    private static let mdFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM/dd"
        return fmt
    }()

    private var dateLabel: String {
        let md = Self.mdFormatter.string(from: date)
        if Calendar.current.isDateInToday(date) { return "今天 \(md)" }
        if Calendar.current.isDateInTomorrow(date) { return "明天 \(md)" }
        let wd = TodoRecurrence.weekdayShortName(Calendar.current.component(.weekday, from: date))
        return "\(md) 周\(wd)"
    }

    private var calendarDateBinding: Binding<Date> {
        Binding(
            get: { date },
            set: { picked in
                let cal = Calendar.current
                let t = cal.dateComponents([.hour, .minute], from: date)
                let d = cal.dateComponents([.year, .month, .day], from: picked)
                var merged = DateComponents()
                merged.year = d.year
                merged.month = d.month
                merged.day = d.day
                merged.hour = t.hour
                merged.minute = t.minute
                merged.second = 0
                if let next = cal.date(from: merged) {
                    date = next
                }
                showCalendar = false
            }
        )
    }

    var body: some View {
        Button {
            showCalendar.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "calendar")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x9FE9FF))
                Text(dateLabel)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(SoftPalette.textPrimary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(SoftPalette.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(showCalendar ? Color(hex: 0x7FD4FF).opacity(0.65) : Color.white.opacity(0.14), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showCalendar, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    quickDayChip("今天", offsetDays: 0)
                    quickDayChip("明天", offsetDays: 1)
                    quickDayChip("后天", offsetDays: 2)
                    Spacer()
                }
                DatePicker("", selection: calendarDateBinding, displayedComponents: [.date])
                    .labelsHidden()
                    .datePickerStyle(.graphical)
                    .colorScheme(.dark)
            }
            .padding(12)
            .background(PanelGlassBackground())
            .preferredColorScheme(.dark)
        }
    }

    private func quickDayChip(_ label: String, offsetDays: Int) -> some View {
        Button {
            let cal = Calendar.current
            if let targetDay = cal.date(byAdding: .day, value: offsetDays, to: Date()) {
                calendarDateBinding.wrappedValue = targetDay
            }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(SoftPalette.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 极速小时/分钟网格选择器：点「时」弹 00–23 网格一键选，点「分」弹 00–55 网格（支持精确输入）
struct GlassClockPicker: View {
    @Binding var date: Date

    @State private var showHourPopover = false
    @State private var showMinutePopover = false
    @State private var exactMinuteText = ""

    private var hour: Int { Calendar.current.component(.hour, from: date) }
    private var minute: Int { Calendar.current.component(.minute, from: date) }

    private func updateTime(hour newHour: Int? = nil, minute newMinute: Int? = nil) {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        if let h = newHour { comps.hour = max(0, min(23, h)) }
        if let m = newMinute { comps.minute = max(0, min(59, m)) }
        comps.second = 0
        if let updated = cal.date(from: comps) {
            date = updated
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                showMinutePopover = false
                showHourPopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    Text(String(format: "%02d", hour))
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .monospacedDigit()
                        .lineLimit(1)
                    Text("时")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(showHourPopover ? 0.16 : 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(showHourPopover ? Color(hex: 0x7FD4FF).opacity(0.70) : Color.white.opacity(0.14), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showHourPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("选择小时")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SoftPalette.textSecondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(38), spacing: 6), count: 6), spacing: 6) {
                        ForEach(0..<24, id: \.self) { h in
                            let selected = h == hour
                            Button {
                                updateTime(hour: h)
                                showHourPopover = false
                            } label: {
                                Text(String(format: "%02d", h))
                                    .font(.system(size: 12.5, weight: selected ? .bold : .medium, design: .rounded))
                                    .foregroundStyle(selected ? Color.white : SoftPalette.textPrimary)
                                    .monospacedDigit()
                                    .frame(width: 38, height: 28)
                                    .background(
                                        selected
                                            ? AnyShapeStyle(
                                                LinearGradient(
                                                    colors: [Color(hex: 0x7A5FFF), Color(hex: 0x3EC8FF)],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                                )
                                            )
                                            : AnyShapeStyle(Color.white.opacity(0.07))
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(12)
                .background(PanelGlassBackground())
                .preferredColorScheme(.dark)
            }

            Text(":")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(SoftPalette.textSecondary)

            Button {
                showHourPopover = false
                exactMinuteText = String(format: "%02d", minute)
                showMinutePopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    Text(String(format: "%02d", minute))
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .monospacedDigit()
                        .lineLimit(1)
                    Text("分")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(showMinutePopover ? 0.16 : 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(showMinutePopover ? Color(hex: 0x7FD4FF).opacity(0.70) : Color.white.opacity(0.14), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showMinutePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("选择分钟")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SoftPalette.textSecondary)

                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 6), count: 4), spacing: 6) {
                        ForEach(Array(stride(from: 0, to: 60, by: 5)), id: \.self) { m in
                            let selected = m == minute
                            Button {
                                updateTime(minute: m)
                                showMinutePopover = false
                            } label: {
                                Text(String(format: "%02d", m))
                                    .font(.system(size: 12.5, weight: selected ? .bold : .medium, design: .rounded))
                                    .foregroundStyle(selected ? Color.white : SoftPalette.textPrimary)
                                    .monospacedDigit()
                                    .frame(width: 44, height: 28)
                                    .background(
                                        selected
                                            ? AnyShapeStyle(
                                                LinearGradient(
                                                    colors: [Color(hex: 0x7A5FFF), Color(hex: 0x3EC8FF)],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                                )
                                            )
                                            : AnyShapeStyle(Color.white.opacity(0.07))
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    SoftDivider()

                    HStack(spacing: 6) {
                        Text("精确")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                        TextField("0-59", text: $exactMinuteText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .multilineTextAlignment(.center)
                            .monospacedDigit()
                            .frame(width: 48)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.09))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .onSubmit {
                                if let m = Int(exactMinuteText.trimmingCharacters(in: .whitespaces)), (0...59).contains(m) {
                                    updateTime(minute: m)
                                    showMinutePopover = false
                                }
                            }
                        Text("分")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                        Spacer()
                        Button("确定") {
                            if let m = Int(exactMinuteText.trimmingCharacters(in: .whitespaces)), (0...59).contains(m) {
                                updateTime(minute: m)
                                showMinutePopover = false
                            }
                        }
                        .buttonStyle(AccentPillButtonStyle())
                        .font(.system(size: 11, weight: .semibold))
                    }
                }
                .padding(12)
                .frame(width: 218)
                .background(PanelGlassBackground())
                .preferredColorScheme(.dark)
            }
        }
    }
}

// MARK: - 统一深色玻璃待办编辑器（与定时任务同风格：分组卡片 + 等宽分段条 + 支持新建与编辑）

private enum TodoRecurrenceTab: Hashable {
    case none, daily, weekdays, weekends, weekly
}

struct TodoEditorView: View {
    @ObservedObject var store: TodoStore
    let editing: Todo?
    let showCloseButton: Bool
    let topSafePadding: CGFloat
    let onDone: () -> Void

    @State private var title = ""
    @State private var note = ""
    @State private var dueDate = Date().addingTimeInterval(30 * 60)
    @State private var recurrenceTab: TodoRecurrenceTab = .none
    @State private var weeklyDays: Set<Int> = [2, 3, 4, 5, 6]
    @State private var leadMinutes: Int = 0
    @State private var repeatIntervalMinutes: Int = 5
    @FocusState private var titleFocused: Bool

    private static let recurrenceOptions: [(TodoRecurrenceTab, String)] = [
        (.none, "不重复"), (.daily, "每天"), (.weekdays, "工作日"), (.weekends, "周末"), (.weekly, "每周")
    ]
    private static let leadOptions: [(Int, String)] = [
        (0, "准点"), (5, "5分"), (15, "15分"), (30, "30分"), (60, "1小时")
    ]
    private static let repeatOptions: [(Int, String)] = [
        (0, "仅一次"), (3, "3分"), (5, "5分"), (10, "10分"), (15, "15分")
    ]

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            // 标题栏
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: editing == nil ? "checklist" : "pencil.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color(hex: 0x9FE9FF), Color(hex: 0xC7B2FF)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        )
                    Text(editing == nil ? "新建待办" : "编辑待办")
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .foregroundStyle(SoftPalette.textPrimary)
                }
                Spacer()
                if showCloseButton {
                    Button(action: onDone) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("右上角置顶弹窗 · ⏎ 保存")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SoftPalette.textTertiary)
                }
            }
            .padding(.top, topSafePadding)

            // 分组 1：待办内容
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel("待办内容")
                TextField("要做什么？例如：下班前关闭云枢应用加速", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SoftPalette.textPrimary)
                    .focused($titleFocused)
                    .onSubmit { save() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.075))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(titleFocused ? Color(hex: 0x7FD4FF).opacity(0.65) : Color.white.opacity(0.14), lineWidth: 1)
                    )

                TextField("备注（可选）", text: $note)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(SoftPalette.textSecondary)
                    .onSubmit { save() }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7.5)
                    .background(Color.white.opacity(0.045))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
            }

            // 分组 2：时间与循环（同款全宽分段条 + 图形日历 + 网格时钟）
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("时间与循环")

                GlassSegmentedBar(options: Self.recurrenceOptions, selection: $recurrenceTab)

                VStack(alignment: .leading, spacing: 10) {
                    if recurrenceTab == .weekly {
                        HStack(spacing: 10) {
                            Text("重复日")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(SoftPalette.textSecondary)
                                .frame(width: 44, alignment: .leading)
                            WeekdayCircleSelector(selectedDays: $weeklyDays)
                        }
                    }

                    HStack(spacing: 10) {
                        Text(recurrenceTab == .none ? "时间" : "时刻")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .frame(width: 44, alignment: .leading)

                        if recurrenceTab == .none {
                            GlassDateButton(date: $dueDate)
                        }
                        GlassClockPicker(date: $dueDate)

                        Spacer(minLength: 0)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.045))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.white.opacity(0.09), lineWidth: 0.75)
                )
            }

            // 分组 3：弹窗提醒策略（提前提醒 + 间隔反复提醒）
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("弹窗提醒策略")

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("提前")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .frame(width: 44, alignment: .leading)
                        GlassSegmentedBar(options: Self.leadOptions, selection: $leadMinutes)
                    }

                    HStack(spacing: 10) {
                        Text("追提醒")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .frame(width: 44, alignment: .leading)
                        GlassSegmentedBar(options: Self.repeatOptions, selection: $repeatIntervalMinutes)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.045))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.white.opacity(0.09), lineWidth: 0.75)
                )
            }

            // 底部按钮
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { onDone() }
                    .buttonStyle(GhostPillButtonStyle())
                    .keyboardShortcut(.cancelAction)

                Button {
                    save()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                        Text(editing == nil ? "保存待办" : "更新待办")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }
                .buttonStyle(AccentPillButtonStyle(isDisabled: !canSave))
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 20)
        .frame(width: 472)
        .background(PanelGlassBackground().ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            loadEditingState()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                titleFocused = true
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(SoftPalette.textSecondary)
    }

    private func loadEditingState() {
        guard let editing else { return }
        title = editing.title
        note = editing.note ?? ""
        dueDate = editing.dueDate
        leadMinutes = editing.leadMinutes
        repeatIntervalMinutes = editing.repeatIntervalMinutes
        switch editing.recurrence {
        case .none:     recurrenceTab = .none
        case .daily:    recurrenceTab = .daily
        case .weekdays: recurrenceTab = .weekdays
        case .weekends: recurrenceTab = .weekends
        case .weekly(let days):
            recurrenceTab = .weekly
            weeklyDays = Set(days.isEmpty ? [2] : days)
        }
    }

    private func buildRecurrence() -> TodoRecurrence {
        switch recurrenceTab {
        case .none:     return .none
        case .daily:    return .daily
        case .weekdays: return .weekdays
        case .weekends: return .weekends
        case .weekly:   return .weekly(weekdays: TodoRecurrence.sortedMonFirst(Array(weeklyDays)))
        }
    }

    private func save() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let rec = buildRecurrence()

        // 循环待办如果只选了时刻且该时刻今天已过，自动对齐到下一个有效循环日
        var resolvedDue = dueDate
        if rec.isRecurring && resolvedDue <= Date() {
            if let next = rec.nextDueDate(from: resolvedDue, after: Date()) {
                resolvedDue = next
            }
        }

        if let editing {
            store.update(
                editing.id,
                title: trimmed,
                dueDate: resolvedDue,
                note: trimmedNote.isEmpty ? nil : trimmedNote,
                recurrence: rec,
                leadMinutes: leadMinutes,
                repeatIntervalMinutes: repeatIntervalMinutes
            )
        } else {
            store.add(
                title: trimmed,
                dueDate: resolvedDue,
                note: trimmedNote.isEmpty ? nil : trimmedNote,
                recurrence: rec,
                leadMinutes: leadMinutes,
                repeatIntervalMinutes: repeatIntervalMinutes
            )
        }
        onDone()
    }
}

/// 独立窗口入口（菜单栏 / 悬浮窗 + 号弹出）
struct AddTodoView: View {
    @ObservedObject var store: TodoStore
    let onDone: () -> Void

    var body: some View {
        TodoEditorView(
            store: store,
            editing: nil,
            showCloseButton: false,
            topSafePadding: 28,
            onDone: onDone
        )
    }
}

// MARK: - 面板卡片（保留兼容）

struct TodoPanelCard: View {
    @ObservedObject var store: TodoStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("待办")
                .font(.caption)
                .foregroundStyle(.secondary)

            if store.todayTodos.isEmpty {
                Text("今天没有待办")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(store.todayTodos) { todo in
                    HStack {
                        Image(systemName: todo.completed ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(todo.completed ? .green : .secondary)
                        Text(todo.title)
                            .font(.caption)
                            .strikethrough(todo.completed)
                            .foregroundStyle(todo.completed ? .secondary : .primary)
                        Spacer()
                    }
                }
            }
        }
    }
}

// MARK: - 设置页（与定时任务同款清爽版式：顶栏 + 新建按钮 + 一行速记 + 精致卡片列表 + 弹窗编辑）

struct TodoSettingsView: View {
    @ObservedObject var store: TodoStore

    enum FilterTab: String, CaseIterable, Identifiable {
        case active = "未完成"
        case all = "全部"
        case completed = "已完成"

        var id: String { rawValue }
    }

    @State private var quickTitle = ""
    @State private var filter: FilterTab = .active
    @State private var showAddSheet = false
    @State private var editingTodo: Todo?
    @FocusState private var quickFocused: Bool

    private var filteredTodos: [Todo] {
        switch filter {
        case .all:       return store.sortedTodos
        case .active:    return store.sortedTodos.filter { !$0.completed }
        case .completed: return store.sortedTodos.filter { $0.completed }
        }
    }

    private var activeCount: Int { store.todos.filter { !$0.completed }.count }
    private var completedCount: Int { store.todos.filter { $0.completed }.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 顶栏（与定时任务页 100% 对齐）
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("待办")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(SoftPalette.textPrimary)
                        Text("支持一次性 / 循环待办、提前提醒与右上角最高层级追提醒")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }

                    Spacer()

                    Button {
                        showAddSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .bold))
                            Text("新建待办")
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .buttonStyle(AccentPillButtonStyle())
                }

                // 极简一行速记条（回车默认 +30 分钟建一条；要配循环/精确时间点右上角「新建待办」）
                SoftGlassContainer(outerRadius: 12, padding: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: 0x9FE9FF))
                            .padding(.leading, 4)

                        TextField("快速记一条待办（默认 30 分钟后提醒），按回车保存…", text: $quickTitle)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .foregroundStyle(SoftPalette.textPrimary)
                            .focused($quickFocused)
                            .onSubmit { addQuickTodo() }

                        if !quickTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("添加") { addQuickTodo() }
                                .buttonStyle(AccentPillButtonStyle())
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                }

                // 筛选条 + 清理已完成 + 统计
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        ForEach(FilterTab.allCases) { tab in
                            let selected = filter == tab
                            Button {
                                withAnimation(.easeOut(duration: 0.14)) { filter = tab }
                            } label: {
                                Text("\(tab.rawValue) \(count(for: tab))")
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Color.white : SoftPalette.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(selected ? Color.white.opacity(0.14) : Color.clear)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.05))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.09), lineWidth: 0.75))

                    if !store.overdueTodos.isEmpty {
                        Text("过期 \(store.overdueTodos.count)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SoftPalette.overdraft)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(SoftPalette.overdraft.opacity(0.14))
                            .clipShape(Capsule())
                    }

                    Spacer()

                    if completedCount > 0 {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) { store.clearCompleted() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "trash")
                                    .font(.system(size: 10.5))
                                Text("清理已完成")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                        }
                        .buttonStyle(GhostPillButtonStyle())
                    }
                }

                // 待办列表卡片（与定时任务行视觉统一）
                SoftGlassContainer(outerRadius: 14, padding: 14) {
                    if filteredTodos.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: filter == .completed ? "checkmark.seal" : "sparkles")
                                .font(.system(size: 14))
                                .foregroundStyle(SoftPalette.textTertiary)
                            Text(emptyMessage)
                                .font(.system(size: 12.5))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                        .padding(.vertical, 12)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(filteredTodos.enumerated()), id: \.element.id) { idx, todo in
                                TodoSettingsRow(
                                    todo: todo,
                                    onToggle: {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            store.toggleComplete(todo.id)
                                        }
                                    },
                                    onCancelReminder: {
                                        store.dismissReminder(todo.id, dueDate: todo.dueDate)
                                    },
                                    onPreviewPopup: {
                                        ReminderManager.shared.previewTodoReminder(todo)
                                    },
                                    onEdit: {
                                        editingTodo = todo
                                    },
                                    onDelete: {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            store.delete(todo.id)
                                        }
                                    }
                                )
                                if idx < filteredTodos.count - 1 {
                                    SoftDivider()
                                }
                            }
                        }
                    }
                }

                Text("数据文件：\(DataPaths.data.path)/todos.json")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SoftPalette.textTertiary)
            }
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 22)
        }
        .sheet(isPresented: $showAddSheet) {
            TodoEditorView(store: store, editing: nil, showCloseButton: true, topSafePadding: 20) {
                showAddSheet = false
            }
        }
        .sheet(item: $editingTodo) { item in
            TodoEditorView(store: store, editing: item, showCloseButton: true, topSafePadding: 20) {
                editingTodo = nil
            }
        }
    }

    private var emptyMessage: String {
        switch filter {
        case .active:    return "目前没有未完成待办，点右上角「新建待办」或在上方速记条直接回车"
        case .completed: return "还没有已完成的待办"
        case .all:       return "还没有待办，点右上角「新建待办」创建第一条"
        }
    }

    private func count(for tab: FilterTab) -> Int {
        switch tab {
        case .all:       return store.todos.count
        case .active:    return activeCount
        case .completed: return completedCount
        }
    }

    private func addQuickTodo() {
        let trimmed = quickTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            _ = store.add(
                title: trimmed,
                dueDate: Date().addingTimeInterval(30 * 60),
                note: nil,
                recurrence: .none,
                leadMinutes: 0,
                repeatIntervalMinutes: 5
            )
        }
        quickTitle = ""
        if filter == .completed { filter = .active }
    }
}

// MARK: - 设置页待办行（与 SchedulerSettingsRow 视觉对齐：30×30 圆角徽章 + 标签 + 测试/编辑/删除）

private struct TodoSettingsRow: View {
    let todo: Todo
    let onToggle: () -> Void
    let onCancelReminder: () -> Void
    let onPreviewPopup: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false
    @FocusState private var cancelReminderFocused: Bool

    private var isOverdue: Bool {
        !todo.completed && todo.dueDate <= Date()
    }

    private static let dateTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt
    }()

    private static let hhmmFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private var formattedDue: String {
        if Calendar.current.isDateInToday(todo.dueDate) {
            return "今天 \(Self.hhmmFormatter.string(from: todo.dueDate))"
        } else if Calendar.current.isDateInTomorrow(todo.dueDate) {
            return "明天 \(Self.hhmmFormatter.string(from: todo.dueDate))"
        }
        return Self.dateTimeFormatter.string(from: todo.dueDate)
    }

    var body: some View {
        HStack(spacing: 10) {
            // 30×30 圆角状态徽章（点一下即勾选完成 / 循环推进下一周期）
            Button(action: onToggle) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            todo.completed
                                ? SoftPalette.active.opacity(0.18)
                                : (todo.recurrence.isRecurring ? Color(hex: 0x7A5FFF).opacity(0.22) : Color.white.opacity(0.08))
                        )
                    Image(systemName: todo.completed ? "checkmark" : (todo.recurrence.isRecurring ? "repeat" : "circle"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            todo.completed
                                ? SoftPalette.active
                                : (todo.recurrence.isRecurring ? Color(hex: 0x9FE9FF) : SoftPalette.textSecondary)
                        )
                }
                .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help(todo.recurrence.isRecurring ? "完成本次并推进到下一个循环日" : "标记完成")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(todo.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .strikethrough(todo.completed)
                        .foregroundStyle(todo.completed ? SoftPalette.textTertiary : SoftPalette.textPrimary)

                    if todo.recurrence.isRecurring {
                        Text(todo.recurrence.shortLabel)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(hex: 0x9FE9FF))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color(hex: 0x4DD0FF).opacity(0.15))
                            .clipShape(Capsule())
                    }

                    if isOverdue {
                        Text("已过期")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SoftPalette.overdraft)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(SoftPalette.overdraft.opacity(0.16))
                            .clipShape(Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text(formattedDue)
                        .font(.system(size: 11.5))
                        .foregroundStyle(isOverdue ? SoftPalette.overdraft : SoftPalette.textSecondary)
                        .monospacedDigit()

                    if let rem = todo.reminderSummary {
                        Text("· \(rem)")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }

                    if let note = todo.note, !note.isEmpty {
                        Text("· \(note)")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            if todo.canCancelReminder {
                Button("取消提醒", action: onCancelReminder)
                    .buttonStyle(GhostPillButtonStyle())
                    .font(.system(size: 11, weight: .medium))
                    .focused($cancelReminderFocused)
                    .keyboardShortcut(cancelReminderFocused ? KeyboardShortcut(.delete, modifiers: .command) : nil)
                    .help("取消本次提醒（聚焦后按 ⌘⌫）")
            }

            if !todo.completed {
                Button(action: onPreviewPopup) {
                    HStack(spacing: 3) {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 9.5))
                        Text("测试")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(GhostPillButtonStyle())
                .help("预览右上角置顶弹窗")
            }

            Button("编辑", action: onEdit)
                .buttonStyle(GhostPillButtonStyle())
                .font(.system(size: 11, weight: .medium))

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(isHovered ? SoftPalette.overdraft.opacity(0.9) : SoftPalette.textTertiary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("删除待办")
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered ? Color.white.opacity(0.045) : Color.clear)
        )
        .onHover { isHovered = $0 }
    }
}

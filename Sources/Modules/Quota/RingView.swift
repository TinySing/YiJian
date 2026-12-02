// RingView.swift — 知我 · 用量环组件 (Soft 风格 v0.7)
// 作者：苏好看（UI） · 落地：程砚舟
// 对应视觉稿：知我-Soft风格视觉稿_v0.7.html
// 用法：RingView(remainingPercent: 72, windowLabel: "5小时窗", resetText: "重置 22:17", status: .active, size: 72)
// v0.9 语义：环弧长 = 剩余额度%，环越满剩越多；中心显示「剩余 X%」（不是已用）
//
// Soft 风格核心变化（vs v0.5）：
// 1. 配色柔化：active 柔蓝绿 #5ac8fa（不是硬绿），overdraft 柔红 #ff6b6b（不是硬红）
// 2. 字重柔化：.bold → .semibold，design .rounded 保留
// 3. spring 阻尼：0.7 → 0.72（更柔和）
// 4. drop-shadow 常驻柔光（不只 hover），hover 时加深
// 5. hover 动效从 easeOut 改 spring
// 6. overdraft 脉冲：opacity 1→0.5，周期 2s（更缓和）

import SwiftUI

struct RingView: View {
    let remainingPercent: Double // 0-100，剩余额度（环弧长与中心数字都用它）
    let windowLabel: String      // 如 "5小时窗"
    let resetText: String        // 如 "重置 22:17"
    let status: QuotaStatus
    let size: CGFloat            // 72 / 52 / 44 / 28
    var compact: Bool = false    // true：只显示环下短标签，不显示重置时间
    /// v2.0：环内窗口名（5 小时 / 7 天 / 本月），size ≥ 48 才画
    var innerTag: String? = nil

    @State private var isHovered: Bool = false
    @State private var animatedPercent: Double = 0

    var body: some View {
        VStack(spacing: compact ? 0 : 4) {
            ZStack {
                // 背景轨道
                Circle()
                    .stroke(trackColor, lineWidth: size * 0.09)

                if status == .unknown {
                    // unknown：虚线环
                    Circle()
                        .stroke(statusColor.opacity(0.45), style: StrokeStyle(lineWidth: size * 0.075, dash: [3, 3]))
                    VStack(spacing: 1) {
                        Text("—")
                            .font(.system(size: size * 0.28, weight: .semibold))
                            .foregroundStyle(statusColor.opacity(0.55))
                        innerTagText
                    }
                } else {
                    // 进度环：弧长 = 剩余比例；v1.4 实色、零模糊
                    Circle()
                        .trim(from: 0, to: min(animatedPercent / 100, 1.0))
                        .stroke(
                            statusColor,
                            style: StrokeStyle(lineWidth: size * 0.09, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    // 中心：剩余百分比（SDK 13 无 .numeric，用 spring value 动画模拟数字过渡）
                    // v2.0：数字下方补窗口名，百分比组整体上移（VStack 居中自动让出标签高度）
                    VStack(spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                            Text("\(Int(remainingPercent))")
                                .font(.system(size: compact ? 15 : size * 0.28, weight: .bold, design: .rounded))
                                .contentTransition(.identity)
                                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: Int(remainingPercent))
                            Text("%")
                                .font(.system(size: size * 0.145, weight: .semibold, design: .rounded))
                                .opacity(0.72)
                        }
                        .foregroundStyle(SoftPalette.ringNumber)
                        .monospacedDigit()

                        innerTagText
                    }
                }
            }
            .frame(width: size, height: size)
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .onHover { hovering in
                withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) {
                    isHovered = hovering
                }
            }

            if compact {
                // v1.8：倒计时已挪到左栏标题下，环下不再重复；空标签直接不占位
                if !windowLabel.isEmpty {
                    Text(windowLabel)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .padding(.top, 4)
                }
                if !resetText.isEmpty {
                    Text(resetText)
                        .font(.system(size: 8.5))
                        .foregroundStyle(SoftPalette.textTertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .padding(.top, 2)
                }
            } else {
                Text(windowLabel)
                    .font(.system(size: max(10, size * 0.17), weight: .medium))
                    .foregroundStyle(SoftPalette.textSecondary)
                Text(resetText)
                    .font(.system(size: max(9, size * 0.15)))
                    .foregroundStyle(SoftPalette.textTertiary)
                    .monospacedDigit()
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) {
                animatedPercent = remainingPercent
            }
        }
        .onChange(of: remainingPercent) { newValue in
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) {
                animatedPercent = newValue
            }
        }
    }

    // MARK: - 清晰配色（v1.4 / v1.6 实色）

    /// v2.0：环内窗口名（5 小时 / 7 天 / 本月）；取不到数时标签照样保留
    @ViewBuilder
    private var innerTagText: some View {
        if let innerTag, size >= 48, !innerTag.isEmpty {
            Text(innerTag)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(SoftPalette.windowName)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var statusColor: Color {
        status.softColor
    }

    /// v1.6：只有用尽时底轨也跟着转玫红，其余白 10%
    private var trackColor: Color {
        status == .overdraft ? SoftPalette.overdraft.opacity(0.42) : SoftPalette.ringTrack
    }
}

// MARK: - 小环变体（Popover / 状态色阶对照用）

struct MiniRingView: View {
    let remainingPercent: Double  // 0-100，剩余额度（环弧长）
    let status: QuotaStatus
    let size: CGFloat

    @State private var animated: Double = 0

    var body: some View {
        let strokeW = max(2.5, size * 0.09)
        ZStack {
            Circle()
                .stroke(SoftPalette.ringTrack, lineWidth: strokeW)
            Circle()
                .trim(from: 0, to: min(max(animated / 100, 0), 1.0))
                .stroke(color, style: StrokeStyle(lineWidth: strokeW, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { animated = remainingPercent }
        }
        .onChange(of: remainingPercent) { v in
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { animated = v }
        }
    }

    private var color: Color {
        status.softColor
    }
}

// MARK: - 横向百分比进度条（按日消耗监测：如公司内部模型每日额度）

struct HorizontalSpendBar: View {
    let percent: Double          // 0-100 已消耗百分比
    let status: QuotaStatus
    var height: CGFloat = 8

    @State private var animatedPercent: Double = 0

    private var clamped: Double {
        min(100, max(0, animatedPercent))
    }

    private var gradientColors: [Color] {
        switch status {
        case .active:
            return [Color(hex: 0x30D158), Color(hex: 0x4DD0FF)]
        case .low:
            return [Color(hex: 0xFF9F0A), Color(hex: 0xFFD166)]
        case .overdraft:
            return [Color(hex: 0xFF375F), Color(hex: 0xFF6B8A)]
        case .unknown:
            return [SoftPalette.unknown, SoftPalette.unknown.opacity(0.6)]
        }
    }

    var body: some View {
        GeometryReader { geo in
            let ratio = clamped / 100.0
            let fillWidth: CGFloat = ratio > 0 ? max(height, geo.size.width * ratio) : 0
            ZStack(alignment: .leading) {
                // 轨道底槽
                Capsule()
                    .fill(Color.white.opacity(0.10))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                    )

                // 发光渐变进度条
                if fillWidth > 0 {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: gradientColors,
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: min(geo.size.width, fillWidth))
                        .shadow(color: status.softColor.opacity(0.45), radius: 4, x: 0, y: 0)
                }
            }
        }
        .frame(height: height)
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.80)) {
                animatedPercent = percent
            }
        }
        .onChange(of: percent) { v in
            withAnimation(.spring(response: 0.55, dampingFraction: 0.80)) {
                animatedPercent = v
            }
        }
    }
}

// MARK: - DeepBank 三色递减柱图标（绿高 → 橙中 → 红低）

struct DeepBankTriBarIcon: View {
    var size: CGFloat = 20

    var body: some View {
        let corner = size * 0.275
        let barW = size * 0.16
        let gap = size * 0.10
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.6)
                )

            HStack(alignment: .bottom, spacing: gap) {
                RoundedRectangle(cornerRadius: barW / 2, style: .continuous)
                    .fill(SoftPalette.active)     // 绿（最高）
                    .frame(width: barW, height: size * 0.58)
                RoundedRectangle(cornerRadius: barW / 2, style: .continuous)
                    .fill(SoftPalette.low)        // 橙（中等）
                    .frame(width: barW, height: size * 0.41)
                RoundedRectangle(cornerRadius: barW / 2, style: .continuous)
                    .fill(SoftPalette.overdraft)  // 红（最低）
                    .frame(width: barW, height: size * 0.25)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 近 7 天花费平滑折线图（方案 2 通栏折线：渐变面积 + 柔和发光曲线 + 节点）

struct SpendSparklineView: View {
    let points: [DailySpendPoint]
    var accentColor: Color = SoftPalette.deepSeekLogo
    var height: CGFloat = 30
    var showNodes: Bool = true

    private var values: [Double] {
        if points.count >= 2 {
            return points.map(\.spend)
        }
        if let only = points.first {
            return [only.spend, only.spend]
        }
        return [0, 0]
    }

    var body: some View {
        GeometryReader { geo in
            let vals = values
            let padX: CGFloat = 4
            let padTop: CGFloat = 4
            let padBot: CGFloat = 3
            let w = max(1, geo.size.width - padX * 2)
            let h = max(1, geo.size.height - padTop - padBot)
            let maxV = vals.max() ?? 0
            let hasVariance = maxV > 0.0001

            let coords: [CGPoint] = vals.enumerated().map { idx, v in
                let x = padX + (vals.count > 1 ? w * CGFloat(idx) / CGFloat(vals.count - 1) : w)
                let norm: CGFloat = hasVariance ? CGFloat(v / maxV) : 0.18
                let y = padTop + h * (1 - norm)
                return CGPoint(x: x, y: y)
            }

            let linePath = smoothPath(through: coords)
            let areaPath: Path = {
                var p = linePath
                if let last = coords.last, let first = coords.first {
                    let bottomY = padTop + h
                    p.addLine(to: CGPoint(x: last.x, y: bottomY))
                    p.addLine(to: CGPoint(x: first.x, y: bottomY))
                    p.closeSubpath()
                }
                return p
            }()

            ZStack {
                // 底部微弱基线
                Path { p in
                    let bottomY = padTop + h
                    p.move(to: CGPoint(x: padX, y: bottomY))
                    p.addLine(to: CGPoint(x: padX + w, y: bottomY))
                }
                .stroke(Color.white.opacity(0.08), lineWidth: 0.6)

                // 曲线下方柔和渐变面积
                areaPath
                    .fill(
                        LinearGradient(
                            colors: [accentColor.opacity(hasVariance ? 0.30 : 0.14), accentColor.opacity(0.01)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )

                // 平滑发光折线
                linePath
                    .stroke(
                        LinearGradient(
                            colors: [accentColor, Color(hex: 0x38BDF8)],
                            startPoint: .leading, endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: accentColor.opacity(0.50), radius: 3.5)

                // 采样点与最新高亮节点
                if showNodes {
                    ForEach(Array(coords.enumerated()), id: \.offset) { idx, pt in
                        let isLast = idx == coords.count - 1
                        if isLast {
                            Circle()
                                .fill(accentColor.opacity(0.32))
                                .frame(width: 10, height: 10)
                                .position(pt)
                            Circle()
                                .fill(Color.white)
                                .frame(width: 5.2, height: 5.2)
                                .position(pt)
                        } else if points.count >= 2 {
                            Circle()
                                .fill(Color(hex: 0x7FD4FF))
                                .frame(width: 3.4, height: 3.4)
                                .position(pt)
                        }
                    }
                }
            }
        }
        .frame(height: height)
    }

    private func smoothPath(through pts: [CGPoint]) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        for i in 1..<pts.count {
            let p0 = pts[i - 1]
            let p1 = pts[i]
            let midX = (p0.x + p1.x) / 2
            path.addCurve(
                to: p1,
                control1: CGPoint(x: midX, y: p0.y),
                control2: CGPoint(x: midX, y: p1.y)
            )
        }
        return path
    }
}

// MARK: - 磨玻璃卡片容器（content 作为布局主体，避免 overlay 导致 ScrollView 内高度塌陷重叠）

struct SoftGlassContainer<Content: View>: View {
    let content: Content
    var outerRadius: CGFloat = 14
    var innerRadius: CGFloat = 12
    var padding: CGFloat = 0

    init(outerRadius: CGFloat = 14, innerRadius: CGFloat = 12, padding: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.content = content()
        self.outerRadius = outerRadius
        self.innerRadius = innerRadius
        self.padding = padding
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .fill(Color.white.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.14), Color.white.opacity(0.05)],
                            startPoint: .top, endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            )
    }
}

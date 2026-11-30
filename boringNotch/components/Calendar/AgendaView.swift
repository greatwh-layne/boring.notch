//
//  AgendaView.swift
//  boringNotch
//
//  工作台标签页：左边是「日程」卡片（进行中 + 下一个，仅本人已接受），
//  右边是「Multica」卡片（正在执行的 agent 任务 + 阻塞的 issue）。
//

import Defaults
import SwiftUI

struct AgendaView: View {
    @ObservedObject private var agenda = AgendaManager.shared
    @ObservedObject private var multica = MulticaManager.shared
    @Default(.showMulticaCard) private var showMulticaCard

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ScheduleCard(agenda: agenda)
            if showMulticaCard {
                MulticaCard(multica: multica)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .onAppear {
            agenda.refresh()
            multica.start()
            multica.refreshNow()
        }
    }
}

// MARK: - 共用样式

private let agendaSecondaryColor = Color(white: 0.62)
private let agendaMutedColor = Color(white: 0.45)

private struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(white: 0.08))
            )
    }
}

private struct CardHeader<Trailing: View>: View {
    let icon: String
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(title)
            Spacer(minLength: 0)
            trailing()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(agendaSecondaryColor)
    }
}

extension CardHeader where Trailing == EmptyView {
    fileprivate init(icon: String, title: String) {
        self.init(icon: icon, title: title, trailing: { EmptyView() })
    }
}

enum AgendaFormat {
    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        return formatter
    }()

    static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE"
        return formatter
    }()

    static func time(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    /// 今天 / 明天 / 周三 12/3
    static func dayLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "明天"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        return weekdayFormatter.string(from: date) + " " + (sameYear ? dayFormatter.string(from: date) : DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .none))
    }

    /// 刚刚 / N 分钟前 / N 小时前 / N 天前
    static func relativePast(_ date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 小时前" }
        return "\(hours / 24) 天前"
    }

    /// 已 3 分钟 / 已 1 小时 20 分
    static func elapsed(_ date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "已 \(minutes) 分钟" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "已 \(hours) 小时" : "已 \(hours) 小时 \(rest) 分"
    }
}

// MARK: - 日程卡片

private struct ScheduleCard: View {
    @ObservedObject var agenda: AgendaManager
    @Default(.agendaLookaheadDays) private var lookaheadDays
    @Environment(\.openURL) private var openURL

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            VStack(alignment: .leading, spacing: 5) {
                CardHeader(icon: "calendar", title: "日程")

                if !agenda.isAuthorized {
                    Text("没有日历访问权限，请在系统设置里授权")
                        .font(.caption)
                        .foregroundStyle(agendaSecondaryColor)
                        .lineLimit(2)
                } else {
                    if let current = agenda.current {
                        currentRow(current)
                    } else {
                        Text("现在没有进行中的日程")
                            .font(.caption)
                            .foregroundStyle(agendaMutedColor)
                            .padding(.vertical, 1)
                    }

                    if let next = agenda.next {
                        nextRow(next)
                    } else if agenda.isAuthorized {
                        Text("未来 \(lookaheadDays) 天没有日程")
                            .font(.caption)
                            .foregroundStyle(agendaMutedColor)
                    }
                }
            }
        }
        .modifier(CardBackground())
    }

    private func currentRow(_ item: AgendaManager.Item) -> some View {
        let event = item.event
        let now = Date()
        let duration = max(1, event.end.timeIntervalSince(event.start))
        let progress = min(max(now.timeIntervalSince(event.start) / duration, 0), 1)
        let remaining = Int(max(0, event.end.timeIntervalSince(now) / 60))

        return Button {
            if let url = event.calendarAppURL() {
                openURL(url)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.red)
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("进行中")
                            .foregroundStyle(.red)
                        Text("\(AgendaFormat.time(event.start)) – \(AgendaFormat.time(event.end))")
                            .foregroundStyle(agendaSecondaryColor)
                        Spacer(minLength: 0)
                        Text(remaining > 0 ? "剩 \(remaining) 分钟" : "即将结束")
                            .foregroundStyle(agendaSecondaryColor)
                    }
                    .font(.caption2.weight(.semibold))

                    Text(event.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    if let location = event.location, !location.isEmpty {
                        Text(location)
                            .font(.caption)
                            .foregroundStyle(agendaSecondaryColor)
                            .lineLimit(1)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color(white: 0.15))
                            Capsule()
                                .fill(Color.red)
                                .frame(width: max(2, geo.size.width * progress))
                        }
                    }
                    .frame(height: 2)
                    .padding(.top, 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func nextRow(_ item: AgendaManager.Item) -> some View {
        let event = item.event

        return Button {
            if let url = event.calendarAppURL() {
                openURL(url)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color(white: 0.3))
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("下一个 · \(AgendaFormat.dayLabel(event.start))")
                            .foregroundStyle(agendaSecondaryColor)
                        if item.status == .pending || item.status == .maybe {
                            Text(item.status == .pending ? "待回复" : "暂定")
                                .foregroundStyle(.orange)
                        }
                        Spacer(minLength: 0)
                        Text(AgendaFormat.time(event.start))
                            .foregroundStyle(.white)
                    }
                    .font(.caption2.weight(.semibold))

                    Text(event.title)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if let location = event.location, !location.isEmpty {
                        Text(location)
                            .font(.caption)
                            .foregroundStyle(agendaSecondaryColor)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Multica 卡片

private struct MulticaCard: View {
    @ObservedObject var multica: MulticaManager
    @Environment(\.openURL) private var openURL
    /// 鼠标悬停的行（用于高亮 + 显示链接提示）
    @State private var hoveredRow: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            CardHeader(icon: "bolt.fill", title: "Multica") {
                headerStatus
            }

            // 阻塞 issue 可能很多，内容超出卡片高度时用滚动代替截断
            ScrollView(.vertical) {
                cardContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .scrollBounceBehavior(.basedOnSize)
        }
        .modifier(CardBackground())
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            if multica.runningTasks.isEmpty && multica.blockedIssues.isEmpty {
                Text("没有执行中的任务，也没有阻塞任务")
                    .font(.caption)
                    .foregroundStyle(agendaMutedColor)
            }
            if !multica.runningTasks.isEmpty {
                sectionHeader(
                    icon: "play.circle.fill", title: "执行中",
                    count: multica.runningTasks.count, color: .blue)
                ForEach(multica.runningTasks) { task in
                    runningRow(task)
                }
            }
            if !multica.blockedIssues.isEmpty {
                sectionHeader(
                    icon: "exclamationmark.triangle.fill", title: "阻塞",
                    count: multica.blockedIssues.count, color: .orange)
                ForEach(multica.blockedIssues) { issue in
                    blockedRow(issue)
                }
            }
        }
        .padding(.trailing, 3)
    }

    @ViewBuilder
    private var headerStatus: some View {
        if let error = multica.errorMessage {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .help(error)
        } else if multica.isRefreshing {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(agendaMutedColor)
        }
    }

    private func sectionHeader(icon: String, title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(title)
            Text("\(count)")
                .foregroundStyle(agendaMutedColor)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
    }

    private func runningRow(_ task: MulticaManager.RunningTask) -> some View {
        let rowID = "task-\(task.id)"
        let url = task.url
        let hovered = hoveredRow == rowID

        return HStack(spacing: 5) {
            Text(MulticaManager.statusLabel(task.status))
                .foregroundStyle(.blue)
                .fixedSize()

            // agent 名最多占 64pt：短名按实际宽度，长名在这里截断，不跟摘要抢空间
            Text(task.agentName)
                .foregroundStyle(agendaSecondaryColor)
                .lineLimit(1)
                .frame(maxWidth: 64, alignment: .leading)
                .fixedSize()

            Text(task.summary.isEmpty ? (task.issueIdentifier ?? "打开任务") : task.summary)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 2)

            if let startedAt = task.startedAt {
                Text(AgendaFormat.elapsed(startedAt))
                    .foregroundStyle(agendaSecondaryColor)
                    .fixedSize()
            }

            linkGlyph(url: url, hovered: hovered)
        }
        .font(.caption)
        .modifier(MulticaRowInteraction(
            url: url, isHovered: $hoveredRow, rowID: rowID, open: { openURL($0) }))
        .help(taskHelp(task))
    }

    private func blockedRow(_ issue: MulticaIssue) -> some View {
        let rowID = "issue-\(issue.id)"
        let url = MulticaManager.issueURL(
            issueID: issue.id, identifier: issue.identifier, workspaceSlug: issue.workspaceSlug)
        let hovered = hoveredRow == rowID

        return HStack(spacing: 5) {
            Text(issue.identifier)
                .foregroundStyle(.orange)
                .underline(hovered)
                .fixedSize()

            Text(issue.title)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 2)

            if let updatedAt = issue.updatedAt {
                Text(AgendaFormat.relativePast(updatedAt))
                    .foregroundStyle(agendaSecondaryColor)
                    .fixedSize()
            }

            linkGlyph(url: url, hovered: hovered)
        }
        .font(.caption)
        .modifier(MulticaRowInteraction(
            url: url, isHovered: $hoveredRow, rowID: rowID, open: { openURL($0) }))
        .help(
            "\(issue.title)\n双击在浏览器中打开：\(url?.absoluteString ?? "未配置工作空间链接")")
    }

    /// 行尾的「可打开」小图标：默认很淡，悬停时变亮
    private func linkGlyph(url: URL?, hovered: Bool) -> some View {
        Image(systemName: url == nil ? "minus.circle" : "arrow.up.right.square")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(hovered ? Color.white.opacity(0.75) : agendaMutedColor.opacity(0.5))
            .fixedSize()
    }

    private func taskHelp(_ task: MulticaManager.RunningTask) -> String {
        var lines = [task.issueIdentifier, task.summary]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        lines.append("双击在浏览器中打开：\(task.url?.absoluteString ?? "未配置工作空间链接")")
        return lines.joined(separator: "\n")
    }
}

/// 行交互：悬停高亮、双击打开浏览器（单击不触发，避免滚动 / 阅读时误开）
private struct MulticaRowInteraction: ViewModifier {
    let url: URL?
    @Binding var isHovered: String?
    let rowID: String
    let open: (URL) -> Void

    func body(content: Content) -> some View {
        content
            .padding(.vertical, 1)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.white.opacity(isHovered == rowID ? 0.08 : 0))
            )
            .contentShape(Rectangle())
            .onHover { inside in
                if inside {
                    isHovered = rowID
                } else if isHovered == rowID {
                    isHovered = nil
                }
            }
            .onTapGesture(count: 2) {
                if let url { open(url) }
            }
    }
}

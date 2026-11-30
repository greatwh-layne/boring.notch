//
//  AgendaManager.swift
//  boringNotch
//
//  工作台 - 日程卡片的数据源。
//  从日历.app（EventKit）读取日程，只保留「本人已接受」的日程，
//  计算出「当前进行中」和「下一个」两个日程。
//

import Defaults
import EventKit
import Foundation

@MainActor
final class AgendaManager: ObservableObject {
    static let shared = AgendaManager()

    /// 一个通过了「本人已接受」过滤的日程，以及本人是通过什么方式识别出来的
    struct Item: Identifiable, Equatable {
        let event: EventModel
        let matchedBy: String
        /// 本人在这条日程里的参与状态（用来在卡片上标记「待回复 / 暂定」）
        let status: AttendanceStatus
        var id: String { event.id }
    }

    /// 当前正在进行中的日程（如有）
    @Published private(set) var current: Item?
    /// 下一个即将开始的日程（如有）
    @Published private(set) var next: Item?
    @Published private(set) var lastUpdated: Date?

    /// 标签页角标：有进行中的日程，或下一个日程临近
    var showBadge: Bool {
        if current != nil { return true }
        guard let next else { return false }
        let minutes = max(0, Defaults[.agendaReminderMinutes])
        return next.event.start.timeIntervalSinceNow <= TimeInterval(minutes * 60)
    }

    /// 日历权限是否已授予
    var isAuthorized: Bool {
        if #available(macOS 14.0, *) {
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        } else {
            return EKEventStore.authorizationStatus(for: .event) == .authorized
        }
    }

    private var eventStoreChangedObserver: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var isRefreshing = false
    /// 上一次写日志时的日程集合，用来避免重复刷屏
    private var lastLoggedSignature: String = ""
    private let log = "📅 [Agenda]"

    private init() {
        eventStoreChangedObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }

        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    deinit {
        if let observer = eventStoreChangedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        ticker?.cancel()
    }

    func refresh() {
        guard !isRefreshing else { return }
        guard Defaults[.showAgendaTab], isAuthorized else {
            clear()
            return
        }

        isRefreshing = true
        let now = Date()
        // 往前多取 1 天，保证跨越很久的长会（例如全天差旅）也能被识别为进行中
        let start = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        let lookaheadDays = min(max(Defaults[.agendaLookaheadDays], 1), 30)
        let end = Calendar.current.date(byAdding: .day, value: lookaheadDays, to: now) ?? now

        Task { @MainActor in
            // 日历设置里勾选了哪些日历，就用哪些（与日历面板保持一致）
            let events = await CalendarManager.shared.fetchEvents(from: start, to: end)
            self.apply(events: events, now: now)
            self.isRefreshing = false
        }
    }

    private func apply(events: [EventModel], now: Date) {
        let accepted = Self.filterAccepted(events, now: now)
        let sorted = accepted.sorted { $0.event.start < $1.event.start }

        var newCurrent: Item?
        var newNext: Item?
        for item in sorted {
            if item.event.start <= now && item.event.end > now {
                if newCurrent == nil { newCurrent = item }
            } else if item.event.start > now {
                if newNext == nil { newNext = item }
                break
            }
        }

        current = newCurrent
        next = newNext
        lastUpdated = now
        logIfNeeded(events: events, accepted: sorted, now: now)
        dumpIfNeeded(events: events, accepted: sorted, now: now)
    }

    /// 只保留「本人参与的日程」：全天日程、生日、提醒不参与「进行中 / 下一个」；
    /// 本人明确拒绝（declined）的不显示，其余（已接受 / 待回复 / 暂定 / 本人组织）都显示。
    static func filterAccepted(_ events: [EventModel], now: Date) -> [Item] {
        let identities = learnSelfIdentities(from: events)
        return events.compactMap { event in
            guard event.type.isEvent, !event.isAllDay, event.end > now else { return nil }
            guard let match = matchSelf(in: event, identities: identities) else { return nil }
            guard match.status != .declined else { return nil }
            return Item(event: event, matchedBy: match.via, status: match.status)
        }
    }

    /// 本人身份的识别结果
    struct SelfMatch {
        let via: String
        let status: AttendanceStatus
        let isOrganizer: Bool
    }

    /// 从窗口内的所有日程中学习「本人」的身份标识（姓名 + 地址）。
    ///
    /// 飞书 CalDAV 里同一个人的地址有两种：真实邮箱（EventKit 能标成 isCurrentUser）和
    /// `noreply_xxx@calendar.feishu.cn` 机器人地址（EventKit 认不出来）。只有姓名是共通的，
    /// 所以先收集「确实被标记成本人」的姓名和地址，再用它们去匹配其余日程。
    /// 学到的东西会持久化，避免某段窗口里恰好没有 isCurrentUser 的日程时又认不出自己。
    static func learnSelfIdentities(from events: [EventModel]) -> Set<String> {
        var learned = Set(Defaults[.agendaLearnedSelfIdentities])
        let before = learned
        for event in events {
            for participant in event.participants where participant.isCurrentUser {
                learned.insert(normalize(participant.name))
                if let url = participant.url {
                    let address = url.absoluteString
                    learned.insert(normalize(address))
                    learned.insert(normalize(
                        address.replacingOccurrences(
                            of: "mailto:", with: "", options: .caseInsensitive)))
                }
            }
        }
        learned.remove("")
        if learned != before {
            Defaults[.agendaLearnedSelfIdentities] = learned.sorted()
        }
        return learned
    }

    /// 识别本人：EventKit 的 isCurrentUser → 关键字 → 学到的身份标识。
    /// 返回 nil 表示这条日程里没有本人。
    static func matchSelf(in event: EventModel, identities: Set<String> = []) -> SelfMatch? {
        let keywords = Defaults[.agendaSelfKeywords]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        var keywordHit: SelfMatch?
        var identityHit: SelfMatch?
        for participant in event.participants {
            if participant.isCurrentUser {
                return SelfMatch(
                    via: "isCurrentUser", status: participant.status,
                    isOrganizer: participant.isOrganizer)
            }
            let haystack = Self.haystack(for: participant)
            if keywordHit == nil, let keyword = keywords.first(where: { haystack.contains($0) }) {
                keywordHit = SelfMatch(
                    via: "关键字「\(keyword)」", status: participant.status,
                    isOrganizer: participant.isOrganizer)
            }
            if identityHit == nil, identities.contains(where: haystack.contains) {
                identityHit = SelfMatch(
                    via: "已识别身份", status: participant.status,
                    isOrganizer: participant.isOrganizer)
            }
        }
        return keywordHit ?? identityHit
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func haystack(for participant: Participant) -> String {
        var text = participant.name.lowercased()
        if let url = participant.url {
            let address = url.absoluteString.lowercased()
            text += " " + address
            // mailto: 地址里的 @ 有时会被编码成 %40，统一还原后再匹配
            if let decoded = address.removingPercentEncoding {
                text += " " + decoded
            }
        }
        return text
    }

    private func clear() {
        current = nil
        next = nil
    }

    // MARK: - 诊断快照

    /// 把窗口内的全部日程（包括「未识别到本人」而被隐藏的）写成一份文本快照，
    /// 用来排查「明明有会议却没有显示」的问题。内容变化时才重写。
    /// 文件位置：~/Library/Logs/BoringNotch/agenda-debug.log
    private var lastDumpSignature = ""

    private func dumpIfNeeded(events: [EventModel], accepted: [Item], now: Date) {
        let signature = events
            .map { "\($0.id)|\($0.title)|\($0.participants.count)|\(Int($0.start.timeIntervalSince1970))" }
            .joined(separator: "\n")
        guard signature != lastDumpSignature else { return }
        lastDumpSignature = signature

        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd EEE HH:mm"
        formatter.locale = Locale(identifier: "zh_CN")

        let lookahead = min(max(Defaults[.agendaLookaheadDays], 1), 30)
        var lines: [String] = []
        lines.append("快照时间 \(formatter.string(from: Date()))  本地时区 \(TimeZone.current.identifier)")
        lines.append(
            "查询窗口 \(formatter.string(from: now.addingTimeInterval(-86400)))"
                + " → \(formatter.string(from: now.addingTimeInterval(TimeInterval(lookahead * 86400))))")
        lines.append(
            "授权状态 \(CalendarManager.shared.calendarAuthorizationStatus.rawValue)"
                + "  本人关键字 \(Defaults[.agendaSelfKeywords])")
        let selected = CalendarManager.shared.selectedCalendarIDs
        lines.append("日历勾选 \(selected.count)/\(CalendarManager.shared.eventCalendars.count)：")
        for calendar in CalendarManager.shared.eventCalendars {
            lines.append(
                "  \(selected.contains(calendar.id) ? "✓" : "✗") \(calendar.title)"
                    + " [\(calendar.account ?? "-")] \(calendar.id)")
        }

        lines.append("窗口内日程 \(events.count) 个：")
        let identities = Self.learnSelfIdentities(from: events)
        lines.append("已学习本人身份 \(identities.count) 个：\(identities.sorted().joined(separator: " | "))")
        for event in events.sorted(by: { $0.start < $1.start }) {
            let shown = accepted.contains { $0.event.id == event.id }
            lines.append(
                "—— [\(shown ? "显示" : "隐藏")] "
                    + "\(formatter.string(from: event.start)) - \(formatter.string(from: event.end))"
                    + " 「\(event.title)」 全天=\(event.isAllDay) 日历=\(event.calendar.title)")
            let match = Self.matchSelf(in: event, identities: identities)
            lines.append(
                "     识别=\(match?.via ?? "未识别到本人")"
                    + "  本人状态=\(match.map { String(describing: $0.status) } ?? "-")"
                    + "  组织者=\(match?.isOrganizer == true)"
                    + "  结束已过=\(event.end <= now)")
            if event.participants.isEmpty {
                lines.append("     参会人：无")
            }
            for participant in event.participants {
                lines.append(
                    "     参会人 \(participant.name) <\(participant.url?.absoluteString ?? "-")>"
                        + " 状态=\(participant.status) 组织者=\(participant.isOrganizer)"
                        + " 本人=\(participant.isCurrentUser)")
            }
        }

        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/BoringNotch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("agenda-debug.log")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Debug logging

    /// 只有当结果集合发生变化时才输出一次明细，避免每 30 秒刷屏
    private func logIfNeeded(events: [EventModel], accepted: [Item], now: Date) {
        guard Defaults[.agendaDebugLogging] else { return }
        let signature = accepted.map { $0.event.id + $0.matchedBy }.joined(separator: "|")
        guard signature != lastLoggedSignature else { return }
        lastLoggedSignature = signature

        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        var lines: [String] = [
            "日程过滤完成：窗口内共 \(events.count) 个日程，本人参与 \(accepted.count) 个"
        ]
        let identities = Self.learnSelfIdentities(from: events)
        for event in events where event.type.isEvent && event.end > now {
            if let match = Self.matchSelf(in: event, identities: identities) {
                let shown = accepted.contains { $0.event.id == event.id }
                lines.append(
                    "  [\(shown ? "显示" : "隐藏")] \(formatter.string(from: event.start)) 「\(event.title)」 "
                        + "本人识别=\(match.via) 本人状态=\(match.status) "
                        + (match.isOrganizer ? "(我是组织者) " : "")
                        + (event.isAllDay ? "(全天，不参与进行中/下一个)" : ""))
            } else {
                lines.append("  [隐藏] \(formatter.string(from: event.start)) 「\(event.title)」 未识别到本人")
            }
        }
        NSLog("%@ %@", log, lines.joined(separator: "\n"))
    }
}

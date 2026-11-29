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
    }

    /// 只保留「参会人里有本人，且本人的状态是已接受」的日程。
    /// 全天日程、生日、提醒都不参与「进行中/下一个」的计算。
    static func filterAccepted(_ events: [EventModel], now: Date) -> [Item] {
        events.compactMap { event in
            guard event.type.isEvent, !event.isAllDay, event.end > now else { return nil }
            guard let match = matchSelf(in: event) else { return nil }
            return Item(event: event, matchedBy: match)
        }
    }

    /// 识别本人：优先用 EventKit 的 isCurrentUser；
    /// 否则用关键字做子串匹配（忽略大小写），匹配参会人的姓名或地址。
    /// 返回nil 表示没找到本人；找到时返回匹配方式（用于调试日志）。
    static func matchSelf(in event: EventModel) -> String? {
        let keywords = Defaults[.agendaSelfKeywords]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        var matchedKeyword: String?
        for participant in event.participants {
            if participant.isCurrentUser {
                return "isCurrentUser"
            }
            if matchedKeyword == nil, !keywords.isEmpty {
                let haystack = Self.haystack(for: participant)
                if let keyword = keywords.first(where: { haystack.contains($0) }) {
                    matchedKeyword = "keyword「\(keyword)」"
                }
            }
        }
        return matchedKeyword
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
            "日程过滤完成：窗口内共 \(events.count) 个日程，本人已接受 \(accepted.count) 个"
        ]
        for event in events where event.type.isEvent && event.end > now {
            if let match = Self.matchSelf(in: event) {
                let status = event.attendance
                let shown = accepted.contains { $0.event.id == event.id }
                lines.append(
                    "  [\(shown ? "显示" : "隐藏")] \(formatter.string(from: event.start)) 「\(event.title)」 "
                        + "本人识别=\(match) 本人状态=\(status) \(event.isAllDay ? "(全天，不参与进行中/下一个)" : "")"
                )
            } else {
                lines.append("  [隐藏] \(formatter.string(from: event.start)) 「\(event.title)」 未识别到本人")
            }
        }
        NSLog("%@ %@", log, lines.joined(separator: "\n"))
    }
}

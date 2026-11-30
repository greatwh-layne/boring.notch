//
//  TabSelectionView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-25.
//

import Defaults
import SwiftUI

struct TabModel: Identifiable {
    let id = UUID()
    let label: String
    let icon: String
    let view: NotchViews
}

let tabs = [
    TabModel(label: "Home", icon: "house.fill", view: .home),
    TabModel(label: "Shelf", icon: "tray.fill", view: .shelf)
]

struct TabSelectionView: View {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var agenda = AgendaManager.shared
    @ObservedObject private var multica = MulticaManager.shared
    @Default(.showAgendaTab) private var showAgendaTab
    @Default(.showMulticaCard) private var showMulticaCard
    @Namespace var animation

    /// 工作台标签：日程有进行中/临近的会时显示红点，否则有执行中的 multica 任务时显示蓝点
    private var agendaBadge: (show: Bool, color: Color) {
        if agenda.showBadge {
            return (true, .red)
        }
        if showMulticaCard && !multica.runningTasks.isEmpty {
            return (true, .blue)
        }
        return (false, .red)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                    TabButton(label: tab.label, icon: tab.icon, selected: coordinator.currentView == tab.view) {
                        withAnimation(.smooth) {
                            coordinator.currentView = tab.view
                        }
                    }
                    .frame(height: 26)
                    .foregroundStyle(tab.view == coordinator.currentView ? .white : .gray)
                    .background {
                        if tab.view == coordinator.currentView {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                        } else {
                            Capsule()
                                .fill(coordinator.currentView == tab.view ? Color(nsColor: .secondarySystemFill) : Color.clear)
                                .matchedGeometryEffect(id: "capsule", in: animation)
                                .hidden()
                        }
                    }
            }
            if showAgendaTab {
                let badge = agendaBadge
                TabButton(
                    label: "工作台",
                    icon: "calendar.badge.clock",
                    selected: coordinator.currentView == .agenda,
                    showBadge: badge.show,
                    badgeColor: badge.color
                ) {
                    withAnimation(.smooth) {
                        coordinator.currentView = .agenda
                        agenda.refresh()
                        multica.refreshNow()
                    }
                }
                .frame(height: 26)
                .foregroundStyle(coordinator.currentView == .agenda ? .white : .gray)
                .background {
                    if coordinator.currentView == .agenda {
                        Capsule()
                            .fill(Color(nsColor: .secondarySystemFill))
                            .matchedGeometryEffect(id: "capsule", in: animation)
                    } else {
                        Capsule()
                            .fill(Color(nsColor: .secondarySystemFill))
                            .matchedGeometryEffect(id: "capsule", in: animation)
                            .hidden()
                    }
                }
            }
        }
        .clipShape(Capsule())
        .onAppear {
            multica.start()
        }
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}

// MARK: - 双指左右滑动切换标签页

extension BoringViewCoordinator {
    /// 标签页顺序（工作台开关打开时排在最后）
    var orderedTabViews: [NotchViews] {
        tabs.map(\.view) + (Defaults[.showAgendaTab] ? [.agenda] : [])
    }

    /// 按顺序切换标签页：offset = +1 下一个，-1 上一个
    func switchTab(by offset: Int) {
        let views = orderedTabViews
        guard views.count > 1, let index = views.firstIndex(of: currentView) else { return }
        let next = (index + offset + views.count) % views.count
        withAnimation(.smooth) {
            currentView = views[next]
        }
        if views[next] == .agenda {
            AgendaManager.shared.refresh()
            MulticaManager.shared.refreshNow()
        }
    }
}

/// 双指横滑切换标签页。系统把两根手指的横滑上报成带 phase 的 scrollWheel 事件，
/// 这里挂一个本地事件监听：横滑占主导时切换标签并吞掉事件，竖向滚动照旧交给卡片里的滚动视图。
@MainActor
final class TabSwipeMonitor {
    static let shared = TabSwipeMonitor()

    private var monitor: Any?
    private var accumulator: CGFloat = 0
    private var isEnabled: (@MainActor () -> Bool)?
    /// 累计横向位移超过这个值才算一次滑动
    private let threshold: CGFloat = 60

    func start(isEnabled: @escaping @MainActor () -> Bool) {
        self.isEnabled = isEnabled
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            // 只把 Sendable 的标量带进主线程，事件对象本身不跨隔离域
            let phase = event.phase
            let momentumPhase = event.momentumPhase
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let isPrecise = event.hasPreciseScrollingDeltas
            let consumed = MainActor.assumeIsolated {
                self.handle(
                    dx: dx, dy: dy, phase: phase,
                    momentumPhase: momentumPhase, isPrecise: isPrecise)
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        isEnabled = nil
        accumulator = 0
    }

    /// 返回 true 表示这条事件已被消费
    private func handle(
        dx: CGFloat,
        dy: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        isPrecise: Bool
    ) -> Bool {
        guard isEnabled?() == true, isPrecise else { return false }
        // 惯性阶段不累计，避免一次手势连翻两页
        guard momentumPhase.isEmpty else { return false }

        if phase.contains(.ended) || phase.contains(.cancelled) {
            accumulator = 0
            return false
        }
        if phase.contains(.began) {
            accumulator = 0
        }

        guard abs(dx) > abs(dy) * 1.5, abs(dx) > 0.5 else { return false }

        if (accumulator > 0) != (dx > 0) {
            accumulator = 0
        }
        accumulator += dx

        if abs(accumulator) >= threshold {
            // scrollingDeltaX > 0 表示两指往左滑，按习惯往左滑是「下一个」
            let step = accumulator > 0 ? 1 : -1
            BoringViewCoordinator.shared.switchTab(
                by: Defaults[.reverseTabSwipe] ? -step : step)
            accumulator = 0
        }
        // 横滑事件不再往下传，免得卡片里的滚动视图出现横向回弹
        return true
    }
}

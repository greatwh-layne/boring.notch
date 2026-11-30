//
//  MulticaManager.swift
//  boringNotch
//
//  工作台 - multica 任务卡片的数据源。
//  multica 没有可用的变更回调（autopilot webhook 是入站触发），所以这里用轻量轮询：
//  定时拉取 agent 任务与 blocked issue，notch 展开时也会立即刷新一次。
//

import Combine
import Defaults
import Foundation

// MARK: - 命令行调用封装

struct CLIResult {
    let status: Int32
    let stdout: Data
    let stderr: String
    var isSuccess: Bool { status == 0 }
}

struct CLIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum CLIRunner {
    /// 运行一个外部命令并等待它结束；超时后终止进程。
    /// stdout / stderr 在不同线程并发读取，避免输出超过管道缓冲区时互相等待。
    static func run(_ path: String, arguments: [String], timeout: TimeInterval = 30) async throws -> CLIResult {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw CLIError(message: "找不到可执行文件：\(path)")
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                process.standardInput = FileHandle.nullDevice

                var environment = ProcessInfo.processInfo.environment
                var pathComponents = [
                    "/usr/local/bin",
                    "/opt/homebrew/bin",
                    (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"),
                ]
                if let current = environment["PATH"] {
                    pathComponents += current.split(separator: ":").map(String.init)
                }
                environment["PATH"] = pathComponents.joined(separator: ":")
                environment["NO_COLOR"] = "1"
                process.environment = environment

                let timer = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    continuation.resume(throwing: error)
                    return
                }

                let group = DispatchGroup()
                var errData = Data()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timer.cancel()
                group.wait()

                continuation.resume(
                    returning: CLIResult(
                        status: process.terminationStatus,
                        stdout: outData,
                        stderr: String(decoding: errData, as: UTF8.self)
                    )
                )
            }
        }
    }
}

// MARK: - multica 数据模型（只声明用得到的字段）

/// 工作空间（workspace）
struct MulticaWorkspace: Decodable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let slug: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case slug
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = (try container.decodeIfPresent(String.self, forKey: .name)) ?? id
        slug = (try container.decodeIfPresent(String.self, forKey: .slug)) ?? ""
    }

    init(id: String, name: String, slug: String) {
        self.id = id
        self.name = name
        self.slug = slug
    }

    /// 不带 --workspace-id，走 CLI 的默认工作空间
    static func cliDefault(slug: String) -> MulticaWorkspace {
        MulticaWorkspace(id: "", name: "默认工作空间", slug: slug)
    }
}

struct MulticaAgent: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let status: String?
    /// 这个 agent 属于哪个工作空间（CLI 按工作空间查询，这里打标记）
    private(set) var workspaceID: String = ""
    private(set) var workspaceName: String = ""

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = (try container.decodeIfPresent(String.self, forKey: .name)) ?? id
        status = try container.decodeIfPresent(String.self, forKey: .status)
    }

    func scoped(to workspace: MulticaWorkspace) -> MulticaAgent {
        var copy = self
        copy.workspaceID = workspace.id
        copy.workspaceName = workspace.name
        return copy
    }
}

struct MulticaTask: Decodable, Equatable {
    let id: String
    let agentID: String
    let issueID: String?
    let status: String
    let createdAt: Date?
    let startedAt: Date?
    let dispatchedAt: Date?
    let triggerSummary: String?
    let attempt: Int?
    let maxAttempts: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case agentID = "agent_id"
        case issueID = "issue_id"
        case status
        case createdAt = "created_at"
        case startedAt = "started_at"
        case dispatchedAt = "dispatched_at"
        case triggerSummary = "trigger_summary"
        case attempt
        case maxAttempts = "max_attempts"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        agentID = try container.decode(String.self, forKey: .agentID)
        issueID = try container.decodeIfPresent(String.self, forKey: .issueID)
        status = (try container.decodeIfPresent(String.self, forKey: .status)) ?? ""
        createdAt = MulticaDate.decode(container, .createdAt)
        startedAt = MulticaDate.decode(container, .startedAt)
        dispatchedAt = MulticaDate.decode(container, .dispatchedAt)
        triggerSummary = try container.decodeIfPresent(String.self, forKey: .triggerSummary)
        attempt = try container.decodeIfPresent(Int.self, forKey: .attempt)
        maxAttempts = try container.decodeIfPresent(Int.self, forKey: .maxAttempts)
    }

    var effectiveStartDate: Date? { startedAt ?? dispatchedAt ?? createdAt }
}

struct MulticaIssue: Decodable, Identifiable, Equatable {
    let id: String
    let identifier: String
    let number: Int
    let title: String
    let status: String?
    let assigneeID: String?
    let assigneeType: String?
    let updatedAt: Date?
    let parentIssueID: String?
    /// 所属工作空间的 slug / 名称（用来拼链接、在设置页分组）
    private(set) var workspaceSlug: String = ""
    private(set) var workspaceName: String = ""

    enum CodingKeys: String, CodingKey {
        case id
        case identifier
        case number
        case title
        case status
        case assigneeID = "assignee_id"
        case assigneeType = "assignee_type"
        case updatedAt = "updated_at"
        case parentIssueID = "parent_issue_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        identifier = (try container.decodeIfPresent(String.self, forKey: .identifier)) ?? id
        number = (try container.decodeIfPresent(Int.self, forKey: .number)) ?? 0
        title = (try container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        status = try container.decodeIfPresent(String.self, forKey: .status)
        assigneeID = try container.decodeIfPresent(String.self, forKey: .assigneeID)
        assigneeType = try container.decodeIfPresent(String.self, forKey: .assigneeType)
        updatedAt = MulticaDate.decode(container, .updatedAt)
        parentIssueID = try container.decodeIfPresent(String.self, forKey: .parentIssueID)
    }

    func scoped(to workspace: MulticaWorkspace) -> MulticaIssue {
        var copy = self
        copy.workspaceSlug = workspace.slug
        copy.workspaceName = workspace.name
        return copy
    }
}

/// multica 返回的时间格式不统一：带时区（+08:00）和带毫秒的 UTC（.770032Z）都有
enum MulticaDate {
    static func decode<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        guard let raw = try? container.decodeIfPresent(String.self, forKey: key) else { return nil }
        return parse(raw)
    }

    static func parse(_ raw: String) -> Date? {
        if let date = fractionalISO8601.date(from: raw) {
            return date
        }
        if let date = plainISO8601.date(from: raw) {
            return date
        }
        // 形如 2026-11-28T22:24:03+08:00
        return offsetFormatter.date(from: raw)
    }

    private static let fractionalISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plainISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let offsetFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
        return formatter
    }()
}

private struct MulticaIssueListResponse: Decodable {
    let issues: [MulticaIssue]
    let total: Int

    private enum CodingKeys: String, CodingKey {
        case issues
        case total
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        issues = (try? container.decode([MulticaIssue].self, forKey: .issues)) ?? []
        total = (try? container.decode(Int.self, forKey: .total)) ?? issues.count
    }
}

/// 纯数据的 CLI 访问层，不绑定任何 actor，可以在后台任务里直接调用
enum MulticaAPI {
    static func runJSON(_ cli: String, _ arguments: [String]) async throws -> Data {
        let result = try await CLIRunner.run(cli, arguments: arguments)
        guard result.isSuccess else {
            var detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.count > 300 {
                detail = String(detail.prefix(300)) + "…"
            }
            throw CLIError(
                message: "multica \(arguments.joined(separator: " ")) 失败（exit \(result.status)）"
                    + (detail.isEmpty ? "" : "：" + detail)
            )
        }
        return result.stdout
    }

    /// --workspace-id 是全局参数，放在子命令前面
    private static func workspaceArguments(_ workspaceID: String?) -> [String] {
        guard let workspaceID, !workspaceID.isEmpty else { return [] }
        return ["--workspace-id", workspaceID]
    }

    static func fetchWorkspaces(_ cli: String) async throws -> [MulticaWorkspace] {
        let data = try await runJSON(cli, ["workspace", "list", "--output", "json"])
        let decoder = JSONDecoder()
        if let workspaces = try? decoder.decode([MulticaWorkspace].self, from: data) {
            return workspaces
        }
        struct Wrapper: Decodable { let workspaces: [MulticaWorkspace] }
        if let wrapper = try? decoder.decode(Wrapper.self, from: data) {
            return wrapper.workspaces
        }
        throw CLIError(message: "multica workspace list 返回了无法解析的数据")
    }

    static func fetchAgents(_ cli: String, workspaceID: String? = nil) async throws -> [MulticaAgent] {
        let data = try await runJSON(
            cli, workspaceArguments(workspaceID) + ["agent", "list", "--output", "json"])
        let decoder = JSONDecoder()
        // 正常返回数组；万一外面套了一层 {"agents": [...]} 也能兼容
        if let agents = try? decoder.decode([MulticaAgent].self, from: data) {
            return agents
        }
        struct Wrapper: Decodable { let agents: [MulticaAgent] }
        if let wrapper = try? decoder.decode(Wrapper.self, from: data) {
            return wrapper.agents
        }
        throw CLIError(message: "multica agent list 返回了无法解析的数据")
    }

    static func fetchTasks(_ cli: String, agentID: String, workspaceID: String? = nil) async throws -> [MulticaTask] {
        let data = try await runJSON(
            cli, workspaceArguments(workspaceID) + ["agent", "tasks", agentID, "--output", "json"])
        return try JSONDecoder().decode([MulticaTask].self, from: data)
    }

    static func fetchBlockedIssues(_ cli: String, workspaceID: String? = nil) async throws -> [MulticaIssue] {
        let data = try await runJSON(
            cli,
            workspaceArguments(workspaceID)
                + ["issue", "list", "--status", "blocked", "--output", "json", "--limit", "50"])
        return try JSONDecoder().decode(MulticaIssueListResponse.self, from: data).issues
    }

    static func fetchIssue(_ cli: String, id: String, workspaceID: String? = nil) async throws -> MulticaIssue {
        let data = try await runJSON(
            cli, workspaceArguments(workspaceID) + ["issue", "get", id, "--output", "json"])
        return try JSONDecoder().decode(MulticaIssue.self, from: data)
    }
}

// MARK: - MulticaManager

@MainActor
final class MulticaManager: ObservableObject {
    static let shared = MulticaManager()

    /// 卡片上展示的一条「正在执行」的 agent 任务
    struct RunningTask: Identifiable, Equatable {
        let id: String
        let agentID: String
        let agentName: String
        let issueID: String?
        let issueIdentifier: String?
        let status: String
        let summary: String
        let startedAt: Date?
        let attempt: Int?
        let maxAttempts: Int?
        let workspaceName: String
        let workspaceSlug: String

        var url: URL? {
            MulticaManager.issueURL(
                issueID: issueID, identifier: issueIdentifier, workspaceSlug: workspaceSlug)
        }
    }

    /// 任务已结束的状态；其它状态（running / queued / waiting…）都算「执行中」
    static let terminalStatuses: Set<String> = [
        "completed", "failed", "cancelled", "canceled", "error", "errored", "timeout", "skipped",
    ]

    @Published private(set) var runningTasks: [RunningTask] = []
    @Published private(set) var blockedIssues: [MulticaIssue] = []
    /// 全部 agent（含所属工作空间），供设置页的关注列表使用
    @Published private(set) var agents: [MulticaAgent] = []
    /// 账号下所有工作空间，供设置页勾选
    @Published private(set) var workspaces: [MulticaWorkspace] = []
    /// 当前实际查询的工作空间
    @Published private(set) var activeWorkspaces: [MulticaWorkspace] = []
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    /// 实际使用的 multica 路径（设置页展示）
    @Published private(set) var resolvedCLIPath: String?

    private var pollTask: Task<Void, Never>?
    private var settingsCancellables: Set<AnyCancellable> = []
    /// 每个工作空间上次做全量任务查询的时间
    private var lastFullScanAt: [String: Date] = [:]
    private var lastActiveAgentIDs: Set<String> = []
    private var lastRefreshStartedAt: Date = .distantPast
    private var lastLoggedSignature: String = ""
    private let logPrefix = "🧩 [Multica]"

    private init() {
        resolvedCLIPath = Self.detectCLIPath()

        // 设置变化后立即重新拉取
        Defaults.publisher(.showMulticaCard)
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNow()
                }
            }
            .store(in: &settingsCancellables)

        Defaults.publisher(.multicaWatchlistAgentIDs)
            .dropFirst()
            .sink { [weak self] _ in
                // 关注范围变了，下一次按全量查询处理
                Task { @MainActor in
                    self?.lastFullScanAt = [:]
                    self?.lastActiveAgentIDs = []
                    self?.refreshNow()
                }
            }
            .store(in: &settingsCancellables)

        Defaults.publisher(.multicaWorkspaceIDs)
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.lastFullScanAt = [:]
                    self?.lastActiveAgentIDs = []
                    self?.refreshNow()
                }
            }
            .store(in: &settingsCancellables)

        Defaults.publisher(.multicaCLIPath)
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.resolvedCLIPath = Self.detectCLIPath()
                    self?.refreshNow()
                }
            }
            .store(in: &settingsCancellables)
    }

    deinit {
        pollTask?.cancel()
    }

    /// 启动轮询；重复调用无副作用
    func start() {
        guard pollTask == nil else { return }
        // 没在设置里填网页地址时，从 CLI 配置里捞一个，保证 issue 链接可用
        Self.loadAppURLFromCLIConfig()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Defaults[.showMulticaCard] {
                    await self.refresh()
                }
                let interval = max(15, Defaults[.multicaPollInterval])
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// notch 展开、设置变化时调用：立即刷新一次（10 秒内不重复）
    func refreshNow() {
        guard Date().timeIntervalSince(lastRefreshStartedAt) > 10 else { return }
        Task { @MainActor in
            await self.refresh()
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        guard Defaults[.showMulticaCard] else {
            runningTasks = []
            blockedIssues = []
            errorMessage = nil
            return
        }

        lastRefreshStartedAt = Date()
        let cli = Self.detectCLIPath()
        resolvedCLIPath = cli
        guard let cli else {
            errorMessage = "未找到 multica 命令行工具，请在设置里填写它的路径"
            return
        }

        do {
            try await performRefresh(cli: cli)
            errorMessage = nil
            lastUpdated = Date()
        } catch {
            // 失败时保留上一次的数据，只在卡片上提示错误
            let message = (error as? CLIError)?.message ?? error.localizedDescription
            errorMessage = message
            NSLog("%@ 刷新失败：%@", logPrefix, message)
        }
    }

    private func performRefresh(cli: String) async throws {
        let started = Date()
        let targets = try await resolveWorkspaces(cli)

        var firstError: Error?
        var allAgents: [MulticaAgent] = []
        var allBlocked: [MulticaIssue] = []

        // 1. 逐个工作空间拉 agent 列表和 blocked issue
        for target in targets {
            do {
                allAgents += try await MulticaAPI.fetchAgents(cli, workspaceID: target.id)
                    .map { $0.scoped(to: target) }
            } catch {
                if firstError == nil { firstError = error }
            }
            do {
                allBlocked += try await MulticaAPI.fetchBlockedIssues(cli, workspaceID: target.id)
                    .map { $0.scoped(to: target) }
            } catch {
                if firstError == nil { firstError = error }
            }
        }

        let knownAgentIDs = Set(agents.map(\.id))
        agents = allAgents

        let watchlist = Defaults[.multicaWatchlistAgentIDs]
        let scoped = watchlist.isEmpty ? allAgents : allAgents.filter { watchlist.contains($0.id) }

        // 2. agent 任务
        //    agent list 自带 status（idle / offline / …）。平时只查「状态不是 idle」和上一轮
        //    还在执行的 agent；每个工作空间单独计时，定期做一次全量，兜底 status 字段不可信的情况。
        let fullScanInterval = TimeInterval(max(1, Defaults[.multicaFullScanMinutes]) * 60)
        let hasNewAgents = scoped.contains { !knownAgentIDs.contains($0.id) }
        var agentsToQuery: [MulticaAgent] = []
        var fullScanWorkspaces: Set<String> = []
        for target in targets {
            let workspaceAgents = scoped.filter { $0.workspaceID == target.id }
            let lastScan = lastFullScanAt[target.id] ?? .distantPast
            let fullScanNeeded = hasNewAgents || started.timeIntervalSince(lastScan) >= fullScanInterval
            if fullScanNeeded {
                lastFullScanAt[target.id] = started
                fullScanWorkspaces.insert(target.id)
            }
            agentsToQuery += workspaceAgents.filter {
                fullScanNeeded
                    || ($0.status != "idle" && $0.status != "offline")
                    || lastActiveAgentIDs.contains($0.id)
            }
        }

        var activeTasks: [MulticaTask] = []
        let chunkSize = 4
        var index = 0
        while index < agentsToQuery.count {
            let chunk = Array(agentsToQuery[index..<min(index + chunkSize, agentsToQuery.count)])
            let results = await withTaskGroup(of: Result<[MulticaTask], Error>.self) { group in
                for agent in chunk {
                    group.addTask {
                        do {
                            return .success(
                                try await MulticaAPI.fetchTasks(
                                    cli, agentID: agent.id, workspaceID: agent.workspaceID))
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                var collected: [Result<[MulticaTask], Error>] = []
                for await result in group {
                    collected.append(result)
                }
                return collected
            }
            for result in results {
                switch result {
                case .success(let tasks):
                    activeTasks += tasks.filter { !Self.terminalStatuses.contains($0.status.lowercased()) }
                case .failure(let error):
                    if firstError == nil { firstError = error }
                }
            }
            index += chunkSize
        }

        // 3. 任务对应的 issue 编号（INTE-244 / LAYN-141 这种），blocked 列表里已有的直接复用
        let workspaceByID = Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let workspaceIDByAgent = Dictionary(
            allAgents.map { ($0.id, $0.workspaceID) }, uniquingKeysWith: { first, _ in first })

        var identifiers: [String: String] = [:]
        for issue in allBlocked {
            identifiers[issue.id] = issue.identifier
        }
        let unresolved = Array(Set(activeTasks.compactMap(\.issueID)).subtracting(identifiers.keys)).prefix(5)
        for issueID in unresolved {
            let agentID = activeTasks.first { $0.issueID == issueID }?.agentID
            let workspace = agentID.flatMap { workspaceIDByAgent[$0] }.flatMap { workspaceByID[$0] } ?? targets.first
            if let issue = try? await MulticaAPI.fetchIssue(cli, id: issueID, workspaceID: workspace?.id) {
                identifiers[issue.id] = issue.identifier
            }
        }

        let names = Dictionary(allAgents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let statuses = Dictionary(allAgents.map { ($0.id, $0.status ?? "") }, uniquingKeysWith: { first, _ in first })

        runningTasks = activeTasks
            .sorted { ($0.effectiveStartDate ?? .distantFuture) < ($1.effectiveStartDate ?? .distantFuture) }
            .map { task in
                let workspace = workspaceIDByAgent[task.agentID].flatMap { workspaceByID[$0] }
                return RunningTask(
                    id: task.id,
                    agentID: task.agentID,
                    agentName: names[task.agentID] ?? String(task.agentID.prefix(8)),
                    issueID: task.issueID,
                    issueIdentifier: task.issueID.flatMap { identifiers[$0] },
                    status: task.status,
                    summary: Self.firstLine(task.triggerSummary),
                    startedAt: task.effectiveStartDate,
                    attempt: task.attempt,
                    maxAttempts: task.maxAttempts,
                    workspaceName: workspace?.name ?? "",
                    workspaceSlug: workspace?.slug ?? ""
                )
            }

        let visibleBlocked = watchlist.isEmpty
            ? allBlocked : allBlocked.filter { issue in
                watchlist.contains(issue.assigneeID ?? "")
            }
        blockedIssues = visibleBlocked.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        lastActiveAgentIDs = Set(activeTasks.map(\.agentID))

        if Defaults[.agendaDebugLogging] {
            let signature = activeTasks.map { $0.id + ":" + $0.status }.sorted().joined(separator: "|")
            if signature != lastLoggedSignature {
                lastLoggedSignature = signature
                let workspaceNames = targets.map(\.name).joined(separator: "、")
                var lines = [
                    "工作空间：\(workspaceNames)；执行中的任务 \(activeTasks.count) 个"
                        + "（本轮查询了 \(agentsToQuery.count)/\(scoped.count) 个 agent"
                        + (fullScanWorkspaces.isEmpty ? "" : "，全量") + "），阻塞 issue \(blockedIssues.count) 个"
                ]
                for task in activeTasks {
                    let agentStatus = statuses[task.agentID] ?? "?"
                    let workspace = workspaceIDByAgent[task.agentID].flatMap { workspaceByID[$0] }?.name ?? "-"
                    lines.append(
                        "  [\(workspace)] \(names[task.agentID] ?? task.agentID) status=\(task.status) agentStatus=\(agentStatus) "
                            + "issue=\(task.issueID.flatMap { identifiers[$0] } ?? task.issueID ?? "-") "
                            + "摘要=\(Self.firstLine(task.triggerSummary))"
                    )
                }
                NSLog("%@ %@", logPrefix, lines.joined(separator: "\n"))
            }
        }

        if let firstError {
            throw firstError
        }
    }

    /// 决定这轮查哪些工作空间：勾选过的用勾选的，否则用 multica 的默认工作空间
    private func resolveWorkspaces(_ cli: String) async throws -> [MulticaWorkspace] {
        let all = try await MulticaAPI.fetchWorkspaces(cli)
        workspaces = all

        let selected = Defaults[.multicaWorkspaceIDs]
        var resolved = selected.isEmpty ? [] : all.filter { selected.contains($0.id) }

        if resolved.isEmpty {
            let defaultID = Self.cliDefaultWorkspaceID()
            if let defaultID, let match = all.first(where: { $0.id == defaultID }) {
                resolved = [match]
            } else if let match = all.first(where: { $0.slug == Defaults[.multicaWorkspaceSlug] }) {
                resolved = [match]
            } else {
                resolved = [.cliDefault(slug: Defaults[.multicaWorkspaceSlug])]
            }
        }

        activeWorkspaces = resolved
        return resolved
    }

    /// multica 配置文件里记录的默认工作空间 id（读不到就返回 nil，退化成不带 --workspace-id）
    nonisolated static func cliDefaultWorkspaceID() -> String? {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".multica/config.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["workspace_id"] as? String,
              !id.isEmpty
        else { return nil }
        return id
    }

    // MARK: - Helpers

    /// 把 issue 链接拼出来：{webBaseURL}/{workspaceSlug}/issues/{identifier}
    /// workspaceSlug 传 nil 时用设置里的保底 slug
    nonisolated static func issueURL(issueID: String?, identifier: String?, workspaceSlug: String? = nil) -> URL? {
        let baseURL = webBaseURL
        let candidate = (workspaceSlug?.isEmpty == false) ? workspaceSlug : Defaults[.multicaWorkspaceSlug]
        let slug = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty else { return nil }
        let address = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let path = slug.isEmpty ? "issues" : "\(slug)/issues"
        let key = (identifier?.isEmpty == false) ? identifier : issueID
        guard let key, !key.isEmpty else { return nil }
        return URL(string: "\(address)/\(path)/\(key)")
    }

    /// 网页版地址：优先用设置里填的，没填就退回 multica CLI 的 `app_url`
    /// （`~/.multica/config.json`），这样不配置也能点开 issue 链接。
    nonisolated static var webBaseURL: String {
        let configured = Defaults[.multicaWebBaseURL]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { return configured }
        if !cachedAppURL.isEmpty { return cachedAppURL }
        return ""
    }

    private nonisolated(unsafe) static var cachedAppURL = ""

    /// 从 multica CLI 配置里读网页版地址，进程内只读一次
    nonisolated static func loadAppURLFromCLIConfig() {
        guard cachedAppURL.isEmpty else { return }
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".multica/config.json")
        guard let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        for key in ["app_url", "web_url", "web_base_url"] {
            if let value = json[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                cachedAppURL = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return
            }
        }
    }

    nonisolated static func statusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "running", "in_progress", "started", "executing":
            return "执行中"
        case "queued", "pending", "dispatched":
            return "排队中"
        case "blocked", "waiting", "paused", "waiting_for_input", "needs_input":
            return "等待中"
        default:
            return status
        }
    }

    nonisolated static func firstLine(_ text: String?) -> String {
        guard let text else { return "" }
        let line = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first.map(String.init) ?? ""
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// multica 路径：设置里填了就用填的，否则在常见位置里找
    nonisolated static func detectCLIPath() -> String? {
        let configured = Defaults[.multicaCLIPath].trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            return FileManager.default.isExecutableFile(atPath: configured) ? configured : nil
        }
        let candidates = [
            "/usr/local/bin/multica",
            "/opt/homebrew/bin/multica",
            "/usr/bin/multica",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/multica"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

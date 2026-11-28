import Foundation
import SwiftUI
import LLMProbeCore

/// The app's single source of truth.
@MainActor
final class AppModel: ObservableObject {
    /// Shared by the SwiftUI scenes and the AppDelegate fallback window.
    static let shared = AppModel()

    @Published private(set) var state: AppState
    @Published var selection: UUID?
    @Published var reports: [UUID: EndpointReport] = [:]
    @Published private(set) var runningID: UUID?
    @Published private(set) var progress: ProbeProgress?
    @Published var plan: ProbePlan = .quick
    @Published private(set) var discovery: DiscoveryResult?
    @Published private(set) var isDiscovering = false
    @Published var searchText = ""
    @Published var showDiscovery = false
    @Published var showEditor = false
    @Published var editorTarget: ProbeEndpoint?
    @Published var banner: Banner?
    @Published var includeLocalServers = true

    /// Interface language. Changing it re-renders every view that observes the
    /// model and is persisted for the next launch.
    @Published var language: AppLanguage {
        didSet {
            guard !isApplyingInitialLanguage else { return }
            LanguageSettings.shared.apply(language)
        }
    }

    /// Interface appearance (System / Light / Dark). Changing it re-applies the
    /// AppKit appearance immediately and is persisted for the next launch.
    @Published var appearance: AppAppearance {
        didSet {
            guard !isApplyingInitialAppearance else { return }
            AppearanceSettings.shared.apply(appearance)
            AppearanceController.apply(appearance)
        }
    }

    private var currentEngine: ProbeEngine?
    private var runTask: Task<Void, Never>?
    private var batchTask: Task<Void, Never>?
    private var discoverTask: Task<DiscoveryResult, Never>?
    private var activeRunToken: UUID?
    private var isApplyingInitialLanguage = true
    private var isApplyingInitialAppearance = true

    struct Banner: Identifiable {
        enum Kind { case info, error }
        let id = UUID()
        var kind: Kind
        var title: String
        var message: String
    }

    init() {
        let preference = LaunchOptions.shared.language ?? LanguageSettings.loadPreference()
        LanguageSettings.shared.apply(preference, persist: false)
        self.language = preference
        let appearancePreference = AppearanceController.launchPreference
        AppearanceSettings.shared.apply(appearancePreference, persist: false)
        self.appearance = appearancePreference
        AppearanceController.apply(appearancePreference)
        let loaded = EndpointStoreFile.loadWithStatus()
        self.state = loaded.state
        selection = state.selectedID ?? state.endpoints.first?.id
        isApplyingInitialLanguage = false
        isApplyingInitialAppearance = false
        if let loadError = loaded.errorMessage {
            self.banner = Banner(
                kind: .error,
                title: L10n.t("状态恢复提示", "State recovery notice"),
                message: loadError
            )
        }
        startLaunchActions()
    }

    /// Injection point used by the screenshot renderer so documentation images
    /// never read the real profile.
    init(state: AppState) {
        let preference = LaunchOptions.shared.language ?? LanguageSettings.loadPreference()
        LanguageSettings.shared.apply(preference, persist: false)
        self.language = preference
        let appearancePreference = AppearanceController.launchPreference
        AppearanceSettings.shared.apply(appearancePreference, persist: false)
        self.appearance = appearancePreference
        AppearanceController.apply(appearancePreference)
        self.state = state
        selection = state.selectedID ?? state.endpoints.first?.id
        isApplyingInitialLanguage = false
        isApplyingInitialAppearance = false
    }

    func setLanguage(_ value: AppLanguage) {
        language = value
    }

    func setAppearance(_ value: AppAppearance) {
        appearance = value
    }

    private func startLaunchActions() {
        if state.autoRunOnLaunch || LaunchOptions.shared.autoRun || ProcessInfo.processInfo.environment["LLM_PROBE_AUTORUN"] != nil {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                self?.runSelected()
            }
        }
        if LaunchOptions.shared.showDiscovery {
            showDiscovery = true
            Task { [weak self] in await self?.discover() }
        }
    }

    // MARK: - Derived data

    var endpoints: [ProbeEndpoint] { state.endpoints }

    var selectedEndpoint: ProbeEndpoint? {
        guard let selection else { return nil }
        return state.endpoints.first { $0.id == selection }
    }

    var selectedReport: EndpointReport? {
        guard let selection else { return nil }
        return reports[selection]
    }

    var history: [HistorySample] {
        guard let endpoint = selectedEndpoint else { return [] }
        return state.history[endpoint.dedupeKey] ?? []
    }

    static func localizedGroupName(_ raw: String) -> String {
        switch raw {
        case "CLI import", "CLI 导入":
            return L10n.t("CLI 导入", "CLI import")
        case "Manual", "手动添加":
            return L10n.t("手动添加", "Manual")
        case "local":
            return L10n.t("本地服务", "Local servers")
        default:
            return raw
        }
    }

    /// Endpoints grouped for the sidebar, by where they were discovered.
    var groupedEndpoints: [(group: String, items: [ProbeEndpoint])] {
        let filtered: [ProbeEndpoint]
        if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            filtered = state.endpoints
        } else {
            let needle = searchText.lowercased()
            filtered = state.endpoints.filter {
                $0.name.lowercased().contains(needle)
                    || $0.model.lowercased().contains(needle)
                    || $0.baseURL.lowercased().contains(needle)
                    || $0.provider.localizedName.lowercased().contains(needle)
            }
        }
        var groups: [String: [ProbeEndpoint]] = [:]
        for endpoint in filtered {
            let rawGroup = endpoint.tags.first ?? "Manual"
            let group = Self.localizedGroupName(rawGroup)
            groups[group, default: []].append(endpoint)
        }
        return groups
            .map { (group: $0.key, items: $0.value.sorted { $0.name < $1.name }) }
            .sorted { lhs, rhs in
                if lhs.group.contains("CC Switch") != rhs.group.contains("CC Switch") {
                    return lhs.group.contains("CC Switch")
                }
                return lhs.group < rhs.group
            }
    }

    var totalTokensSpent: Int {
        reports.values.reduce(0) { $0 + $1.totalMetrics.totalTokens }
    }

    // MARK: - Discovery

    func discover() async {
        guard !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }

        let task = Task<DiscoveryResult, Never> { [includeLocalServers] in
            if LaunchOptions.shared.demoDiscovery {
                try? await Task.sleep(nanoseconds: 600_000_000)
                return DemoDiscovery.result()
            } else {
                return await ConfigDiscovery.scan(includeLocalServers: includeLocalServers)
            }
        }
        discoverTask = task
        let result = await task.value
        discoverTask = nil
        guard !Task.isCancelled else { return }

        discovery = result
        state.lastDiscovery = result.scannedAt
        save()
        let found = result.sources.filter { $0.status == .found }.count
        banner = Banner(
            kind: .info,
            title: L10n.t("探测完成", "Discovery finished"),
            message: L10n.t(
                "在 \(found) 个来源中找到 \(result.endpoints.count) 个端点，确认后才会加入列表。",
                "Found \(result.endpoints.count) endpoints across \(found) sources. They are added only after you confirm."
            )
        )
    }

    var pendingDiscoveryCount: Int { discovery?.endpoints.count ?? 0 }

    @discardableResult
    func importDiscovered() -> Int {
        guard let result = discovery, !result.endpoints.isEmpty else { return 0 }
        mergeDiscovered(result.endpoints)
        state.lastDiscovery = result.scannedAt
        discovery = nil
        save()
        let found = result.sources.filter { $0.status == .found }.count
        banner = Banner(
            kind: .info,
            title: L10n.t("已导入", "Imported"),
            message: L10n.t(
                "已从 \(found) 个来源导入 \(result.endpoints.count) 个端点。",
                "Imported \(result.endpoints.count) endpoints from \(found) sources."
            )
        )
        return result.endpoints.count
    }

    func cancelDiscovery() {
        discoverTask?.cancel()
        discoverTask = nil
        isDiscovering = false
        discovery = nil
    }

    private func mergeDiscovered(_ discovered: [ProbeEndpoint]) {
        var byKey: [String: [Int]] = [:]
        for (index, endpoint) in state.endpoints.enumerated() {
            byKey[endpoint.dedupeKey, default: []].append(index)
        }
        for endpoint in discovered {
            let candidates = byKey[endpoint.dedupeKey] ?? []
            let fp = endpoint.credentialFingerprint
            let matchIndex = candidates.first { idx in
                let existingFP = state.endpoints[idx].credentialFingerprint
                return existingFP == nil || fp == nil || existingFP == fp
            }
            if let index = matchIndex {
                var existing = state.endpoints[index]
                existing.baseURL = endpoint.baseURL
                existing.auth = endpoint.auth.secret.isNone ? existing.auth : endpoint.auth
                existing.declaredContextWindow = existing.declaredContextWindow ?? endpoint.declaredContextWindow
                existing.declaredMaxOutputTokens = existing.declaredMaxOutputTokens ?? endpoint.declaredMaxOutputTokens
                existing.knownModels = endpoint.knownModels.isEmpty ? existing.knownModels : endpoint.knownModels
                existing.origin = endpoint.origin ?? existing.origin
                existing.tags = Array(Set(existing.tags + endpoint.tags)).sorted()
                existing.updatedAt = Date()
                state.endpoints[index] = existing
            } else {
                byKey[endpoint.dedupeKey, default: []].append(state.endpoints.count)
                state.endpoints.append(endpoint)
            }
        }
        if selection == nil { selection = state.endpoints.first?.id }
    }

    // MARK: - Probing

    func runSelected() {
        guard let endpoint = selectedEndpoint else { return }
        run(endpoint)
    }

    func run(_ endpoint: ProbeEndpoint) {
        guard runningID == nil else { return }
        runTask = Task { [weak self] in
            await self?.executeRun(endpoint)
        }
    }

    private func executeRun(_ endpoint: ProbeEndpoint) async {
        let token = UUID()
        activeRunToken = token
        runningID = endpoint.id
        progress = nil

        let engine = ProbeEngine()
        currentEngine = engine
        let plan = self.plan
        let cache = state.cache

        let report = await engine.run(endpoint: endpoint, plan: plan, cache: cache) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, self.activeRunToken == token, self.runningID == endpoint.id else { return }
                self.progress = update
            }
        }

        guard activeRunToken == token, !Task.isCancelled else { return }
        let endpointStillExists = state.endpoints.contains(where: { $0.id == endpoint.id })
        if endpointStillExists {
            reports[endpoint.id] = report
            state.cache.store(report)
            appendHistory(report)
            save()
        }
        if activeRunToken == token {
            activeRunToken = nil
            runningID = nil
            progress = nil
            currentEngine = nil
            runTask = nil
        }
    }

    func runAll() {
        guard runningID == nil else { return }
        let targets = state.endpoints.filter(\.enabled)
        guard !targets.isEmpty else {
            banner = Banner(
                kind: .info,
                title: L10n.t("没有可探测的端点", "No enabled endpoints"),
                message: L10n.t("所有端点都已停用，或列表为空。", "All endpoints are disabled or the list is empty.")
            )
            return
        }
        batchTask = Task { [weak self] in
            guard let self else { return }
            defer { self.batchTask = nil }
            for endpoint in targets {
                if Task.isCancelled { break }
                guard self.state.endpoints.contains(where: { $0.id == endpoint.id && $0.enabled }) else { continue }
                await self.executeRun(endpoint)
            }
        }
    }

    func cancelRun() {
        activeRunToken = nil
        currentEngine?.cancel()
        currentEngine = nil
        runTask?.cancel()
        runTask = nil
        batchTask?.cancel()
        batchTask = nil
        runningID = nil
        progress = nil
    }

    private func appendHistory(_ report: EndpointReport) {
        let sample = HistorySample(
            date: report.finishedAt,
            timeToFirstTokenMS: report.totalMetrics.timeToFirstTokenMS,
            outputTokensPerSecond: report.totalMetrics.outputTokensPerSecond,
            tokens: report.totalMetrics.totalTokens,
            verdict: report.verdict
        )
        var list = state.history[report.endpoint.dedupeKey] ?? []
        list.append(sample)
        if list.count > 60 { list.removeFirst(list.count - 60) }
        state.history[report.endpoint.dedupeKey] = list
    }

    func clearHistory() {
        guard let endpoint = selectedEndpoint else { return }
        state.history[endpoint.dedupeKey] = []
        save()
    }

    func setAutoRun(_ enabled: Bool) {
        state.autoRunOnLaunch = enabled
        save()
    }

    // MARK: - CRUD

    func beginAdd() {
        editorTarget = ProbeEndpoint(
            name: "",
            provider: .custom,
            wireAPI: .openAIChat,
            baseURL: "http://127.0.0.1:11434/v1",
            model: "llama3.1",
            tags: ["Manual"]
        )
        showEditor = true
    }

    func beginEdit(_ endpoint: ProbeEndpoint) {
        editorTarget = endpoint
        showEditor = true
    }

    func toggleEnabled(_ endpoint: ProbeEndpoint) {
        guard let index = state.endpoints.firstIndex(where: { $0.id == endpoint.id }) else { return }
        state.endpoints[index].enabled.toggle()
        state.endpoints[index].updatedAt = Date()
        save()
    }

    func commitEditor(_ endpoint: ProbeEndpoint) {
        var value = endpoint
        value.updatedAt = Date()
        if let index = state.endpoints.firstIndex(where: { $0.id == value.id }) {
            let previous = state.endpoints[index]
            state.endpoints[index] = value
            if previous.baseURL != value.baseURL
                || previous.model != value.model
                || previous.wireAPI != value.wireAPI
                || previous.auth != value.auth
                || previous.extraHeaders != value.extraHeaders {
                reports[value.id] = nil
            }
        } else {
            state.endpoints.append(value)
        }
        selection = value.id
        state.selectedID = value.id
        save()
    }

    func delete(_ endpoint: ProbeEndpoint) {
        if runningID == endpoint.id {
            cancelRun()
        }
        state.endpoints.removeAll { $0.id == endpoint.id }
        reports[endpoint.id] = nil
        if selection == endpoint.id { selection = state.endpoints.first?.id }
        save()
    }

    func duplicate(_ endpoint: ProbeEndpoint) {
        var copy = endpoint
        copy.id = UUID()
        copy.name += L10n.t(" 副本", " copy")
        copy.createdAt = Date()
        copy.updatedAt = Date()
        state.endpoints.append(copy)
        selection = copy.id
        save()
    }

    func removeAll() {
        cancelRun()
        state.endpoints.removeAll()
        reports.removeAll()
        selection = nil
        save()
    }

    // MARK: - Persistence

    func save() {
        state.selectedID = selection
        if !EndpointStoreFile.save(state) {
            banner = Banner(
                kind: .error,
                title: L10n.t("保存失败", "Save failed"),
                message: L10n.t("无法安全写入本机状态文件。", "Could not securely write the local state file.")
            )
        }
    }

    var stateFileURL: URL { EndpointStoreFile.stateURL }

    // MARK: - Export

    func exportReport(_ report: EndpointReport) -> String {
        ReportExporter.markdown(report, history: state.history[report.endpoint.dedupeKey] ?? [])
    }
}

/// Renders a report as Markdown for sharing.
enum ReportExporter {
    static func markdown(_ report: EndpointReport, history: [HistorySample]) -> String {
        var secrets: [String] = []
        if let resolved = SecretResolver.resolve(report.endpoint.auth.secret) { secrets.append(resolved) }
        secrets.append(contentsOf: report.endpoint.extraHeaders.values)
        secrets.append(contentsOf: report.endpoint.auth.extraHeaders.values)

        var lines: [String] = []
        lines.append(L10n.t("# LLMProbe 报告 · \(Redactor.scrub(report.endpoint.name, knownSecrets: secrets))", "# LLMProbe report · \(Redactor.scrub(report.endpoint.name, knownSecrets: secrets))"))
        lines.append("")
        lines.append(L10n.t("- 协议：\(report.endpoint.wireAPI.localizedName)", "- Protocol: \(report.endpoint.wireAPI.localizedName)"))
        lines.append(L10n.t("- Base URL：`\(Redactor.scrubURL(report.endpoint.baseURL, knownSecrets: secrets))`", "- Base URL: `\(Redactor.scrubURL(report.endpoint.baseURL, knownSecrets: secrets))`"))
        lines.append(L10n.t("- 模型：`\(report.endpoint.model)`", "- Model: `\(report.endpoint.model)`"))
        if let origin = report.endpoint.origin { lines.append(L10n.t("- 来源：\(origin.shortDescription)", "- Source: \(origin.shortDescription)")) }
        lines.append(L10n.t("- 结论：**\(report.verdict.localizedName)**", "- Verdict: **\(report.verdict.localizedName)**"))
        lines.append(L10n.t("- 时间：\(ISO8601DateFormatter().string(from: report.startedAt))", "- Started: \(ISO8601DateFormatter().string(from: report.startedAt))"))
        let metrics = report.totalMetrics
        lines.append(L10n.t("- 耗时：\(Fmt.duration(report.durationMS))，消耗 \(metrics.totalTokens) tokens", "- Duration: \(Fmt.duration(report.durationMS)), \(metrics.totalTokens) tokens spent"))
        if let ttft = metrics.timeToFirstTokenMS { lines.append(L10n.t("- 首 token：\(Fmt.duration(ttft))", "- Time to first token: \(Fmt.duration(ttft))")) }
        if let speed = metrics.outputTokensPerSecond { lines.append(L10n.t("- 输出速度：\(Fmt.speed(speed)) tok/s", "- Output speed: \(Fmt.speed(speed)) tok/s")) }
        lines.append("")
        lines.append(L10n.t("## 探针结果", "## Probe results"))
        lines.append("")
        lines.append(L10n.t("| 探针 | 状态 | 结果 | 耗时 | tokens |", "| Probe | Status | Result | Duration | tokens |"))
        lines.append("| --- | --- | --- | --- | --- |")
        for outcome in report.outcomes {
            let detail = Redactor.scrub(outcome.summary, knownSecrets: secrets).replacingOccurrences(of: "|", with: "\\|")
            lines.append("| \(outcome.kind.localizedName) | \(outcome.status.localizedName) | \(detail) | \(Fmt.duration(outcome.durationMS)) | \(outcome.metrics.totalTokens) |")
        }
        lines.append("")
        lines.append(L10n.t("## 能力矩阵", "## Capability matrix"))
        lines.append("")
        for finding in report.capabilityEvidence {
            lines.append(L10n.t("- \(finding.capability.localizedName)：\(finding.level.localizedName)（\(finding.evidence.localizedName)）", "- \(finding.capability.localizedName): \(finding.level.localizedName) (\(finding.evidence.localizedName))"))
        }
        if !history.isEmpty {
            lines.append("")
            lines.append(L10n.t("## 历史", "## History"))
            lines.append("")
            for sample in history.suffix(10) {
                let speed = Fmt.speed(sample.outputTokensPerSecond)
                lines.append(L10n.t("- \(ISO8601DateFormatter().string(from: sample.date))：\(speed) tok/s，\(sample.tokens) tokens，\(sample.verdict.localizedName)", "- \(ISO8601DateFormatter().string(from: sample.date)): \(speed) tok/s, \(sample.tokens) tokens, \(sample.verdict.localizedName)"))
            }
        }
        return lines.joined(separator: "\n")
    }
}

import SwiftUI
import LLMProbeCore

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.endpoints.isEmpty {
                emptySidebar
            } else {
                let groups = model.groupedEndpoints
                Group {
                    if groups.isEmpty {
                        VStack(spacing: 8) {
                            Spacer(minLength: 0)
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 22))
                                .foregroundStyle(.tertiary)
                            Text(L10n.t("没有匹配的端点", "No matching endpoints"))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            Button(L10n.t("清空搜索", "Clear search")) {
                                model.searchText = ""
                            }
                            .controlSize(.small)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 12)
                    } else {
                        List(selection: $model.selection) {
                            ForEach(groups, id: \.group) { group in
                                Section {
                                    ForEach(group.items) { endpoint in
                                        SidebarRow(
                                            endpoint: endpoint,
                                            verdict: model.reports[endpoint.id]?.verdict,
                                            isRunning: model.runningID == endpoint.id,
                                            language: model.language
                                        )
                                        .tag(endpoint.id)
                                        .contextMenu {
                                            Button(L10n.t("运行探针", "Run probe")) { model.run(endpoint) }
                                                .disabled(model.runningID != nil)
                                            Button(L10n.t("编辑…", "Edit…")) { model.beginEdit(endpoint) }
                                            Button(endpoint.enabled ? L10n.t("停用", "Disable") : L10n.t("启用", "Enable")) {
                                                model.toggleEnabled(endpoint)
                                            }
                                            Button(L10n.t("复制", "Duplicate")) { model.duplicate(endpoint) }
                                            Divider()
                                            Button(L10n.t("删除", "Delete"), role: .destructive) { model.delete(endpoint) }
                                        }
                                    }
                                } header: {
                                    HStack(spacing: 6) {
                                        Text(group.group)
                                        Spacer()
                                        Text("\(group.items.count)")
                                            .foregroundStyle(.tertiary)
                                    }
                                    .font(.caption.weight(.semibold))
                                }
                            }
                        }
                        .listStyle(.sidebar)
                    }
                }
                .searchable(text: $model.searchText, placement: .sidebar, prompt: L10n.t("搜索端点或模型", "Search endpoints or models"))
            }

            Divider()
            footer
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
    }

    private var emptySidebar: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "tray")
                .font(.system(size: 22, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(L10n.t("还没有端点", "No endpoints yet"))
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(L10n.t("用下面的按钮自动探测或手动添加。", "Use the buttons below to auto-discover or add one."))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 210)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Label(L10n.t("\(model.endpoints.count) 个端点", "\(model.endpoints.count) endpoints"), systemImage: "circle.grid.2x2")
            if model.totalTokensSpent > 0 {
                Label("\(Fmt.tokens(model.totalTokensSpent)) tokens", systemImage: "number")
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                model.showDiscovery = true
                Task { await model.discover() }
            } label: {
                Label(L10n.t("自动探测", "Auto-discover"), systemImage: "sparkle.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .help(L10n.t("读取 CC Switch、Codex CLI、Claude Code、OpenCode 等本地配置", "Reads local configs from CC Switch, Codex CLI, Claude Code, OpenCode and more"))

            SettingsButton()

            Button {
                model.beginAdd()
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel(L10n.t("手动添加端点", "Add endpoint manually"))
            .help(L10n.t("手动添加端点", "Add an endpoint by hand"))
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

struct SettingsButton: View {
    @EnvironmentObject private var model: AppModel
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel(L10n.t("快捷设置", "Quick settings"))
        .help(L10n.t("设置", "Settings"))
        .popover(isPresented: $showPopover, arrowEdge: .trailing) {
            SettingsPopover(onOpenFullSettings: {
                showPopover = false
                SettingsWindowController.shared.show()
            })
            .environmentObject(model)
        }
    }
}

struct SettingsPopover: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmRemoveAll = false
    var onOpenFullSettings: () -> Void

    private var displayStatePath: String {
        if LaunchOptions.shared.demoDiscovery {
            return "~/Library/Application Support/LLMProbe/state.json"
        }
        return PathTools.abbreviate(model.stateFileURL.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("快捷设置", "Quick settings")).font(.headline)
                Spacer()
                Button(L10n.t("全部设置…", "All settings…")) {
                    onOpenFullSettings()
                }
                .controlSize(.small)
                .buttonStyle(.link)
            }

            Toggle(L10n.t("打开应用时自动探测当前端点", "Probe the selected endpoint on launch"), isOn: Binding(
                get: { model.state.autoRunOnLaunch },
                set: { model.setAutoRun($0) }
            ))
            .toggleStyle(.switch)

            Toggle(L10n.t("自动探测时扫描本地模型服务", "Scan local model servers while discovering"), isOn: $model.includeLocalServers)
                .toggleStyle(.switch)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("数据位置", "Data location")).font(.caption.weight(.semibold))
                Text(displayStatePath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text(L10n.t("文件权限 0600，仅保存在本机。", "File mode 0600. Stored on this Mac only."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Divider()

            HStack {
                Button(L10n.t("清空当前历史", "Clear selected history")) { model.clearHistory() }
                    .controlSize(.small)
                    .disabled(model.history.isEmpty)
                Spacer()
                Button(L10n.t("移除全部端点", "Remove all endpoints"), role: .destructive) {
                    confirmRemoveAll = true
                }
                .controlSize(.small)
                .disabled(model.endpoints.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 310)
        .confirmationDialog(
            L10n.t("确定移除全部端点吗？", "Remove all endpoints?"),
            isPresented: $confirmRemoveAll,
            titleVisibility: .visible
        ) {
            Button(L10n.t("移除全部", "Remove all"), role: .destructive) {
                model.removeAll()
            }
            Button(L10n.t("取消", "Cancel"), role: .cancel) {}
        }
    }
}

struct SidebarRow: View {
    let endpoint: ProbeEndpoint
    let verdict: HealthVerdict?
    let isRunning: Bool
    let language: AppLanguage

    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill((verdict?.color ?? .secondary).opacity(0.16))
                    .frame(width: 26, height: 26)
                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: verdict?.symbolName ?? "circle.dashed")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(verdict?.color ?? .secondary)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(endpoint.name)
                        .lineLimit(1)
                        .font(.callout)
                    if !endpoint.enabled {
                        Text(L10n.t("已停用", "Disabled"))
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 5) {
                    Text(endpoint.provider.localizedName)
                    Text("·")
                    Text(endpoint.wireAPI.localizedShortName)
                    if endpoint.isLocalHost {
                        Text("·")
                        Image(systemName: "house.fill").font(.system(size: 8))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .opacity(endpoint.enabled ? 1.0 : 0.58)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

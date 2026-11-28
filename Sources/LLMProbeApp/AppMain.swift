import AppKit
import SwiftUI
import LLMProbeCore

@main
struct LLMProbeAppMain: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup("LLMProbe") {
            ContentView()
                .environmentObject(model)
                .frame(
                    minWidth: 1080,
                    idealWidth: 1340,
                    maxWidth: .infinity,
                    minHeight: 680,
                    idealHeight: 880,
                    maxHeight: .infinity
                )
        }
        .defaultSize(width: 1340, height: 880)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L10n.t("添加端点…", "Add endpoint…")) { model.beginAdd() }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(model.showEditor || model.showDiscovery)
                Button(L10n.t("自动探测本地配置…", "Discover local configuration…")) {
                    model.showDiscovery = true
                    Task { await model.discover() }
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(model.showEditor || model.showDiscovery)
            }
            CommandGroup(replacing: .appSettings) {
                Button(L10n.t("设置…", "Settings…")) { SettingsWindowController.shared.show() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu(L10n.t("探针", "Probe")) {
                Button(L10n.t("运行当前端点", "Run selected endpoint")) { model.runSelected() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.selectedEndpoint == nil || model.runningID != nil || model.showEditor || model.showDiscovery)
                Button(L10n.t("运行全部启用端点", "Run all enabled endpoints")) { model.runAll() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.endpoints.filter(\.enabled).isEmpty || model.runningID != nil || model.showEditor || model.showDiscovery)
                Button(L10n.t("取消运行", "Cancel")) { model.cancelRun() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(model.runningID == nil)
                Divider()
                Picker(L10n.t("强度", "Plan"), selection: $model.plan) {
                    Text(L10n.t("免费（不消耗输出 token）", "Free (no completion tokens)")).tag(ProbePlan.free)
                    Text(L10n.t("快速", "Quick")).tag(ProbePlan.quick)
                    Text(L10n.t("深度", "Deep")).tag(ProbePlan.deep)
                }
            }
        }
    }
}

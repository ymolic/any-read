#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI

@MainActor
public struct DiagnosticSettingsView: View {
    private let logger: Diagnostics
    private let lifecycle: DiagnosticLifecycle
    private let scope: @MainActor () -> String
    private let enabledKey: String
    private let uploadKey: String
    private let supportsRemoteUpload: Bool
    @State private var enabled = true
    @State private var automatic = false
    @State private var level = "debug"
    @State private var files: [DiagnosticFile] = []
    @State private var status = ""
    @State private var busy = false
    public init(logger: Diagnostics, lifecycle: DiagnosticLifecycle, scope: @escaping @MainActor () -> String,
                enabledKey: String = "AnyDiagnostics.enabled", uploadKey: String = "AnyDiagnostics.autoUpload",
                supportsRemoteUpload: Bool = false) {
        self.logger = logger; self.lifecycle = lifecycle; self.scope = scope; self.enabledKey = enabledKey; self.uploadKey = uploadKey
        self.supportsRemoteUpload = supportsRemoteUpload
    }
    public var body: some View {
        List {
            Section {
                Toggle("记录调试日志", isOn: $enabled).onChange(of: enabled) { value in
                    UserDefaults.standard.set(value, forKey: enabledKey); lifecycle.refreshIdentity()
                }
                Picker("最低日志级别", selection: $level) {
                    ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.rawValue.uppercased()).tag($0.rawValue) }
                }.onChange(of: level) { value in
                    UserDefaults.standard.set(value, forKey: "AnyDiagnostics.minimumLevel"); lifecycle.refreshIdentity()
                }
                if supportsRemoteUpload {
                    Toggle("自动上传", isOn: $automatic).onChange(of: automatic) { value in
                        UserDefaults.standard.set(value, forKey: uploadKey); lifecycle.refreshIdentity()
                    }
                }
            } footer: {
                Text(supportsRemoteUpload
                     ? "按天存储，保留最近 7 天，最多 64 MiB。登录同源服务端后可按需同步；访客日志仅留本机。"
                     : "按天在设备本地存储，保留最近 7 天，最多 64 MiB；所有诊断日志仅保存在本机。")
            }
            Section {
                if supportsRemoteUpload {
                    Button(busy ? "上传中…" : "立即上传当前账号日志") {
                        busy = true
                        Task {
                            defer { busy = false }
                            do { let n = try await lifecycle.uploadNow(); status = "已上传 \(n) 个分片 · \(lifecycle.uploader.status)" }
                            catch { status = "暂未上传，稍后自动重试" }
                            await reload()
                        }
                    }.disabled(busy || !enabled)
                }
                Button("刷新文件列表") { Task { await reload() } }
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("本地日志分片") {
                ForEach(files, id: \.url) { file in
                    NavigationLink {
                        DiagnosticFilePreview(logger: logger, scope: scope(), day: file.day)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.day + " · " + String(file.url.deletingPathExtension().lastPathComponent.prefix(8)))
                            let fileStateText = supportsRemoteUpload
                                ? (file.uploaded ? "已上传" : file.url.pathExtension == "blocked" ? "服务器拒收" : "待上传")
                                : "仅存本机"
                            Text("\(file.bytes / 1024) KiB · " + fileStateText)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(supportsRemoteUpload ? "调试与诊断" : "本地调试日志")
        .task {
            enabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
            automatic = supportsRemoteUpload && (UserDefaults.standard.object(forKey: uploadKey) as? Bool ?? false)
            level = UserDefaults.standard.string(forKey: "AnyDiagnostics.minimumLevel") ?? "debug"
            await reload()
        }
    }
    private func reload() async {
        let captured = scope()
        let result = (try? await logger.files(scope: captured)) ?? []
        files = scope() == captured ? result : []
    }
}
private struct DiagnosticFilePreview: View {
    let logger: Diagnostics; let scope: String; let day: String
    @State private var text = ""
    var body: some View {
        ScrollView { Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
            .navigationTitle(day)
            .task { text = (try? await logger.preview(scope: scope, day: day)) ?? "无法读取日志" }
    }
}
#endif

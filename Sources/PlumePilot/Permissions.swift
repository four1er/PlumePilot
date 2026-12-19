import AVFoundation
import AppKit
import Combine
import SwiftUI

enum Microphone {
    static var status: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: return "notDetermined"
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }
    static var label: String {
        switch status {
        case "authorized": return "已授权"
        case "notDetermined": return "首次开启语音时请求"
        case "denied": return "未允许"
        case "restricted": return "受限"
        default: return "未知"
        }
    }
    static func settings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct AccessState: Equatable {
    var ax: Bool
    var screen: Bool
    static func read() -> AccessState {
        AccessState(ax: AXIsProcessTrusted(), screen: CGPreflightScreenCaptureAccess())
    }
    var report: String { "AX=\(ax ? 1 : 0) SCREEN=\(screen ? 1 : 0) MIC=\(Microphone.status)" }
}

/// Poll the actual app. A menu-bar panel need never become the active application.
@MainActor final class PermissionModel: ObservableObject {
    @Published var status = AccessState.read()
    @Published var fresh: AccessState?
    @Published var info = "只检查授权状态，不读取屏幕内容。"
    @Published var time = Date()
    @Published var checking = false

    func tick() {
        let next = AccessState.read()
        if next != status {
            status = next
            fresh = nil
            info = "权限变化已检测到"
        }
        if next.ax && next.screen && !info.hasPrefix("已复制") { info = "辅助功能和录屏已生效。语音需单独开启。" }
        time = Date()
    }

    func update() {
        tick()
        guard !checking else { return }
        checking = true
        let executable = Bundle.main.executableURL
        Task {
            let probe: AccessState? = await Task.detached {
                guard let executable else { return nil }
                let proc = Process()
                proc.executableURL = executable
                proc.arguments = ["--permissions"]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                do { try proc.run() } catch { return nil }
                proc.waitUntilExit()
                let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                guard proc.terminationStatus == 0, result.contains("AX="), result.contains("SCREEN=") else {
                    return nil
                }
                return AccessState(ax: result.contains("AX=1"), screen: result.contains("SCREEN=1"))
            }.value
            tick()
            fresh = probe
            checking = false
            if !status.screen && probe?.screen == true || !status.ax && probe?.ax == true {
                info = "新的进程已识别权限，请点「重启并复查」。"
            } else if !status.ax || !status.screen {
                info = "仍有权限未生效。如果已打开系统开关，请重启并复查。"
            }
        }
    }

    func request(_ accessibility: Bool) {
        let name = accessibility ? "辅助功能" : "屏幕录制"
        info = "已请求\(name)。若没有弹窗，请点右侧「系统设置」。"
        if accessibility {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        } else {
            _ = CGRequestScreenCaptureAccess()
        }
        tick()
    }

    func open(_ accessibility: Bool) {
        let key = accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        info = "找到 PlumePilot 并打开开关。列表里没有时，用下方路径手动添加。"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(key)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionsPane: View {
    @ObservedObject var permissions: PermissionModel
    let restart: () -> Void
    private let appURL = Bundle.main.bundleURL
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            row("辅助功能", permissions.status.ax, permissions.fresh?.ax, true)
            row("屏幕与系统音频录制", permissions.status.screen, permissions.fresh?.screen, false)
            HStack {
                Label("麦克风", systemImage: "mic")
                Text(Microphone.label).foregroundStyle(.secondary)
                Spacer()
                Button("系统设置", action: Microphone.settings)
            }
            HStack {
                Text(permissions.info).font(.callout).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true)
                Spacer()
                Button(permissions.checking ? "检测中…" : "重新检测") { permissions.update() }.disabled(permissions.checking)
                Button("重启并复查", action: restart)
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path)).resizable().frame(
                        width: 32, height: 32
                    )
                    .onDrag { NSItemProvider(object: appURL as NSURL) }
                    Text("列表里没有 PlumePilot？").font(.headline)
                    Spacer()
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([appURL]) }
                    Button("复制路径") {
                        let clipboard = NSPasteboard.general
                        clipboard.clearContents()
                        clipboard.setString(appURL.path, forType: .string)
                        permissions.info = "已复制应用路径。点系统列表的 ＋，按 ⇧⌘G 后粘贴。"
                    }
                }
                Text("点「复制路径」，再点系统权限列表下方的 ＋。按 ⇧⌘G，粘贴并回车，选中应用后点「打开」。")
                    .fixedSize(horizontal: false, vertical: true)
                Text(appURL.path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(2)
            }
        } header: {
            HStack {
                Text("系统权限")
                Spacer()
                Text("每秒检测 · " + permissions.time.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .onAppear { permissions.tick() }
        .onReceive(timer) { _ in permissions.tick() }
    }
    private func row(_ label: String, _ enabled: Bool, _ fresh: Bool?, _ ax: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: enabled ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(enabled ? Color.green : .orange)
            Text(label)
            Text(enabled ? "已生效" : (fresh == true ? "待重启" : "未生效"))
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(enabled ? Color.green : .orange)
            Spacer()
            if !enabled && fresh != true { Button("请求权限") { permissions.request(ax) } }
            Button("系统设置") { permissions.open(ax) }
        }
    }
}

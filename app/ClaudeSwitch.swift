// 菜单栏应用：只负责界面，所有操作都交给同目录打包进来的 claude-switch 脚本。
import AppKit
import ServiceManagement
import SwiftUI

// MARK: - 数据

struct Account: Decodable, Identifiable, Equatable {
    let id: String
    let label: String
    let named: Bool
    let active: Bool
    let saved: Bool
    let savedAt: Double?
    let share: Bool
    let sessions: Int
    let current: Bool
    let gateway: String?
    let problem: String?

    var isGateway: Bool { gateway != nil }

    var detail: String {
        if let gateway { return problem ?? "\(gateway) · \(sessions) 个会话" }
        guard saved else { return "\(sessions) 个会话 · 登录还没保存" }
        return "\(sessions) 个会话" + (share ? "" : " · 会话不共享")
    }
}

struct Status: Decodable {
    let accounts: [Account]
    let signedIn: Bool
    let claudeRunning: Bool
    let unfinished: Bool
}

struct Counts: Decodable {
    let added: Int
    let updated: Int
    let missing: Int

    var text: String {
        if added + updated == 0 { return "没有需要同步的会话。" }
        var parts: [String] = []
        if added > 0 { parts.append("新增 \(added) 个") }
        if updated > 0 { parts.append("更新 \(updated) 个") }
        return "会话将" + parts.joined(separator: "、") + "。"
    }
}

/// 面板里需要用户确认或填写的一步。
enum Step: Equatable {
    case use(Account, String)
    case add
    case sync(String)
    case rename(Account)
    case remove(Account)
}

// MARK: - 调用脚本

struct CommandError: LocalizedError {
    let errorDescription: String?
}

enum Script {
    static var path: String {
        Bundle.main.path(forResource: "claude-switch", ofType: nil)
            ?? ProcessInfo.processInfo.environment["CLAUDE_SWITCH_SCRIPT"] ?? ""
    }

    /// 运行脚本，逐行回报输出，返回全部标准输出；失败时抛出脚本给的提示。
    static func run(_ arguments: [String], onLine: (@Sendable (String) -> Void)? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), out = Pipe(), err = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-B", "-u", path] + arguments
                var env = ProcessInfo.processInfo.environment
                env["PYTHONIOENCODING"] = "utf-8"
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = out
                process.standardError = err
                do { try process.run() } catch {
                    done.resume(throwing: CommandError(errorDescription: "无法运行脚本：\(error.localizedDescription)"))
                    return
                }
                // 错误输出很短，标准输出按行读到结束后再读它
                var all = Data(), rest = Data()
                while case let chunk = out.fileHandleForReading.availableData, !chunk.isEmpty {
                    all.append(chunk)
                    rest.append(chunk)
                    while let end = rest.firstIndex(of: 10) {
                        let line = String(decoding: rest[rest.startIndex..<end], as: UTF8.self)
                        rest = Data(rest[(end + 1)...])
                        onLine?(line)
                    }
                }
                let problem = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    done.resume(returning: String(decoding: all, as: UTF8.self))
                } else {
                    let text = problem.trimmingCharacters(in: .whitespacesAndNewlines)
                    done.resume(throwing: CommandError(
                        errorDescription: text.hasPrefix("✗ ") ? String(text.dropFirst(2)) : text))
                }
            }
        }
    }

    static func json<T: Decodable>(_ type: T.Type, _ arguments: [String]) async throws -> T {
        try JSONDecoder().decode(type, from: Data(try await run(arguments).utf8))
    }
}

// MARK: - 状态

@MainActor
final class Model: ObservableObject {
    static let shared = Model()

    @Published var status: Status?
    @Published var step: Step?
    @Published var busy: String?
    @Published var log: [String] = []
    @Published var result: (ok: Bool, text: String)?
    @Published var draft = ""

    func refresh() async {
        guard busy == nil else { return }
        do {
            let latest = try await Script.json(Status.self, ["list", "--json"])
            let current = latest.accounts.first(where: \.active)
            // 刚登录了新账号：收起上一条提示，露出起名入口
            if let current, !current.named, current.id != status?.accounts.first(where: \.active)?.id { result = nil }
            status = latest
        } catch {
            if status == nil { result = (false, error.localizedDescription) }
        }
    }

    func ask(_ next: Step) {
        result = nil
        if case .rename(let account) = next { draft = account.named ? account.label : "" }
        step = next
    }

    func askUse(_ account: Account) async {
        let counts = try? await Script.json(Counts.self, ["use", account.id, "--dry-run", "--json"])
        // 网关默认不共享会话，没有要同步的就不提
        let sync = counts.map { $0.added + $0.updated == 0 && account.isGateway ? "" : $0.text } ?? ""
        ask(.use(account, sync + (account.problem.map { "\n注意：\($0)，切过去会连不上。" } ?? "")))
    }

    func askSync() async {
        do {
            let counts = try await Script.json(Counts.self, ["sync", "--dry-run", "--json"])
            if counts.added + counts.updated == 0 {
                step = nil
                result = (true, counts.text)
            } else {
                ask(.sync(counts.text))
            }
        } catch { result = (false, error.localizedDescription) }
    }

    func confirm() async {
        guard let step else { return }
        switch step {
        case .use(let account, _): await perform("正在切换到“\(account.label)”", ["use", account.id])
        case .add: await perform("正在打开登录页", ["add"])
        case .sync: await perform("正在同步会话", ["sync"])
        case .remove(let account): await perform("正在删除", ["remove", account.id])
        case .rename(let account):
            let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            await perform("正在保存", ["rename", "--", account.id, name])
        }
    }

    func share(_ account: Account, _ on: Bool) async {
        await perform("正在保存", ["share", account.id, on ? "on" : "off"])
    }

    private func perform(_ title: String, _ arguments: [String]) async {
        guard busy == nil else { return }
        (busy, step, result, log) = (title, nil, nil, [])
        do {
            let output = try await Script.run(arguments) { line in
                Task { @MainActor in self.log.append(line) }
            }
            let lines = output.split(separator: "\n").filter { !$0.hasSuffix("……") }  // 去掉过程提示
            result = (true, lines.joined(separator: "\n"))
        } catch {
            let undone = log.last { $0.contains("恢复") || $0.contains("还原") }
            result = (false, [error.localizedDescription, undone].compactMap { $0 }.joined(separator: "\n"))
        }
        busy = nil
        await refresh()
    }
}

// MARK: - 界面

struct Panel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let status = model.status {
                accounts(status)
            } else if model.result == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(24)
            }
            notice
            Divider()
            footer
        }
        .frame(width: 320)
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Claude 账号").font(.headline)
            Spacer()
            if let status = model.status {
                Circle().fill(status.claudeRunning ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(status.claudeRunning ? "运行中" : "未运行").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    @ViewBuilder private func accounts(_ status: Status) -> some View {
        VStack(spacing: 2) {
            if status.accounts.isEmpty {
                Text("Claude 还没有登录").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(16)
            }
            ForEach(status.accounts) { AccountRow(account: $0, model: model) }
        }
        .padding(6)
        .disabled(model.busy != nil)
        HStack(spacing: 8) {
            Button { model.ask(.add) } label: { Label("添加账号", systemImage: "plus") }
            Button { Task { await model.askSync() } } label: {
                Label("同步会话", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(status.accounts.count < 2 || !status.signedIn)
            .help("把其他账号的会话补到当前账号")
        }
        .disabled(model.busy != nil)
        .padding(.horizontal, 14).padding(.bottom, 12)
    }

    @ViewBuilder private var notice: some View {
        if let busy = model.busy {
            Card {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).fontWeight(.medium)
                }
                if let line = model.log.last { Text(line).font(.caption).foregroundStyle(.secondary) }
            }
        } else if let step = model.step {
            StepCard(step: step, model: model)
        } else if let result = model.result {
            Card {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.ok ? .green : .orange)
                    Text(result.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { model.result = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭提示")
                }
            }
        } else if model.status?.unfinished == true {
            Card { Text("上次切换没有完成，下次操作时会先自动恢复。") }
        } else if let current = model.status?.accounts.first(where: \.active), !current.named {
            Card {
                HStack {
                    Text("先给当前账号起个名字，方便区分。")
                    Spacer()
                    Button("起名") { model.ask(.rename(current)) }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            LoginToggle()
            Spacer()
            Button("退出") { NSApp.terminate(nil) }.disabled(model.busy != nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

struct AccountRow: View {
    let account: Account
    @ObservedObject var model: Model
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if !account.active { Task { await model.askUse(account) } }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: account.active ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(account.active ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.label).fontWeight(account.active ? .semibold : .regular).lineLimit(1)
                        Text(account.detail).font(.caption)
                            .foregroundStyle(account.problem == nil ? Color.secondary : .orange)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!account.active && !account.saved)
            .accessibilityLabel(account.active ? "当前账号 \(account.label)" : "切换到 \(account.label)")
            Menu {
                if !account.isGateway { Button("改名…") { model.ask(.rename(account)) } }
                Toggle(account.isGateway ? "和订阅账号互相同步会话" : "会话同步给其他账号", isOn: Binding(get: { account.share },
                                                   set: { on in Task { await model.share(account, on) } }))
                    .disabled(!account.saved)
                if !account.current && !account.isGateway {
                    Divider()
                    Button("删除保存的登录…", role: .destructive) { model.ask(.remove(account)) }
                }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("\(account.label) 的更多操作")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovering && !account.active ? 0.07 : 0)))
        .onHover { hovering = $0 }
    }
}

struct StepCard: View {
    let step: Step
    @ObservedObject var model: Model
    @FocusState private var focused: Bool

    var body: some View {
        Card {
            Text(title).fontWeight(.medium)
            if case .rename = step {
                TextField("比如：工作号", text: $model.draft)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { Task { await model.confirm() } }
                    .onAppear { focused = true }
            } else {
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { model.step = nil }.keyboardShortcut(.cancelAction)
                Button(action) { Task { await model.confirm() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isRename && model.draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var isRename: Bool { if case .rename = step { return true } else { return false } }

    private var title: String {
        switch step {
        case .use(let account, _): return "切换到“\(account.label)”？"
        case .add: return "添加另一个账号？"
        case .sync: return "同步会话到当前账号？"
        case .rename: return "账号名称"
        case .remove(let account): return "删除“\(account.label)”保存的登录？"
        }
    }

    private var message: String {
        let restart = "Claude 会重启，正在运行的会话会中断。"
        switch step {
        case .use(_, let counts), .sync(let counts): return restart + counts
        case .add: return restart + "当前账号会先保存，然后打开登录页。请不要在 Claude 里点“退出登录”。"
        case .remove: return "会话不受影响。以后再用这个账号需要重新登录。"
        case .rename: return ""
        }
    }

    private var action: String {
        switch step {
        case .use: return "切换"
        case .add: return "继续"
        case .sync: return "同步"
        case .rename: return "保存"
        case .remove: return "删除"
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 12).padding(.bottom, 12)
    }
}

struct LoginToggle: View {
    @State private var on = SMAppService.mainApp.status == .enabled

    var body: some View {
        Toggle("开机时启动", isOn: Binding(get: { on }, set: { want in
            do {
                if want { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Model.shared.result = (false, "没有设置成功：\(error.localizedDescription)")
            }
            on = SMAppService.mainApp.status == .enabled
        }))
        .toggleStyle(.checkbox).font(.callout)
    }
}

// MARK: - 应用

#if !SNAPSHOT
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?

    /// 菜单栏图标可能被刘海或图标管理工具挡住，所以双击应用时直接显示窗口；开机自启时不弹。
    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    private func showWindow() {
        if window == nil {
            let new = NSWindow(contentViewController: NSHostingController(rootView: Panel(model: Model.shared)))
            new.title = "Claude Switch"
            new.styleMask = [.titled, .closable, .miniaturizable]
            new.isReleasedWhenClosed = false
            new.collectionBehavior = .moveToActiveSpace
            new.delegate = self
            new.center()
            window = new
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Model.shared.busy == nil ? .terminateNow : .terminateCancel  // 切换中途不退出
    }
}

@main
struct ClaudeSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model.shared

    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            Image(systemName: model.busy == nil ? "person.2.circle" : "arrow.triangle.2.circlepath.circle")
                .accessibilityLabel("Claude 账号切换")
        }
        .menuBarExtraStyle(.window)
    }
}
#endif

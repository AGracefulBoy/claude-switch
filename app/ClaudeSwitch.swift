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
    let share: Bool
    let sessions: Int
    let current: Bool
    let gateway: String?
    let problem: String?

    var isGateway: Bool { gateway != nil }
    var name: String { named ? label : "未命名账号" }
    var mark: String { isGateway ? "网" : named ? String(label.prefix(1)).uppercased() : "?" }

    var detail: String {
        if let problem { return problem }
        if !saved { return "\(sessions) 个会话 · 登录还没保存" }
        return "\(sessions) 个会话" + (share || isGateway ? "" : " · 不给其他账号")
    }
}

struct Status: Decodable, Equatable {
    let accounts: [Account]
    let signedIn: Bool
    let claudeRunning: Bool
    let unfinished: Bool
    let adding: Bool
    let previous: String?

    var active: Account? { accounts.first(where: \.active) }
}

struct Counts: Decodable, Equatable {
    let added: Int
    let updated: Int
    let sources: [String: Int]

    var total: Int { added + updated }
}

/// 要交给脚本、会重启 Claude 的操作。
struct Job {
    enum Kind { case use, add, sync }
    let kind: Kind
    let title: String
    let arguments: [String]
    let account: Account?
    var steps: [String]
    var step = 0

    static let names = ["settle": "等 Claude 写完登录，约 35 秒", "quit": "退出 Claude", "save": "保存当前登录",
                        "login": "换上新登录", "sync": "同步会话", "open": "重新打开 Claude"]

    init(_ kind: Kind, _ title: String, _ arguments: [String], account: Account?, syncs: Bool = true) {
        (self.kind, self.title, self.arguments, self.account) = (kind, title, arguments, account)
        switch kind {
        case .use: steps = ["quit", "save", "login"] + (syncs ? ["sync"] : []) + ["open"]
        case .add: steps = ["quit", "save", "login", "open"]
        case .sync: steps = ["quit", "sync", "open"]
        }
    }

    func text(_ key: String) -> String {
        if kind == .add && key == "login" { return "准备登录页" }
        if kind == .use && key == "login" && account?.isGateway == true { return "换到第三方网关" }
        return Self.names[key] ?? key
    }

    mutating func reach(_ key: String) {
        if key == "settle" && !steps.contains(key) { steps.insert(key, at: 0) }
        if let i = steps.firstIndex(of: key) { step = i }
    }
}

struct Failure {
    let job: Job
    let text: String
    /// 脚本确认登录和会话都没有改动
    let safe: Bool
}

enum Page: Equatable { case home, add, sync, settings, detail(String) }

// MARK: - 调用脚本

struct CommandError: LocalizedError {
    let errorDescription: String?
    var output = ""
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
                env["CLAUDE_SWITCH_PROGRESS"] = "1"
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
                        errorDescription: text.hasPrefix("✗ ") ? String(text.dropFirst(2)) : text,
                        output: String(decoding: all, as: UTF8.self)))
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
    @Published var page = Page.home
    @Published var run: Job?
    @Published var failure: Failure?
    @Published var toast: String?
    @Published var problem: String?
    /// 展开着确认的那一行，以及切过去会同步多少会话
    @Published var open: String?
    @Published var openCounts: Counts?
    /// 当前账号可以同步多少会话
    @Published var counts: Counts?
    @Published var laterNaming = false
    @Published private var colors = UserDefaults.standard.dictionary(forKey: "colors") as? [String: Int] ?? [:]
    private var saving = false

    private var loop: Task<Void, Never>?
    private var visible = false
    private var seen: [Date?] = []

    func start() {
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in self.visibilityChanged() }
            }
        watch()
    }

    /// 面板打开、关上或被完全挡住时调整刷新节奏。
    func visibilityChanged() {
        // 菜单栏图标自己也是窗口，按宽度排除
        let now = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.frame.width > 300 }
        if now != visible {
            visible = now
            watch()
        }
    }

    /// 看得见面板时每 5 秒刷新；看不见时只查文件时间，登录或账号变了才运行脚本更新菜单栏图标。
    private func watch() {
        loop?.cancel()
        let visible = visible
        loop = Task {
            var first = true
            while !Task.isCancelled {
                let stamps = Self.stamps()
                if visible || stamps != seen {
                    await refresh()
                    seen = stamps
                }
                if visible && (first || counts == nil) { await countSync() }
                first = false
                try? await Task.sleep(for: .seconds(visible ? 5 : 30), tolerance: .seconds(visible ? 1 : 10))
            }
        }
    }

    private static func stamps() -> [Date?] {
        ["Library/Application Support/Claude/config.json",
         "Library/Application Support/Claude/claude_desktop_config.json", ".claude-switch/state.json"].map {
            let path = NSHomeDirectory() + "/" + $0
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
    }

    func refresh() async {
        guard run == nil, !saving else { return }
        do {
            let latest = try await Script.json(Status.self, ["list", "--json"])
            guard run == nil, !saving else { return }
            assignColors(latest.accounts)
            if latest.active?.id != status?.active?.id {
                (counts, open) = (nil, nil)
                laterNaming = false
            }
            if latest != status { status = latest }  // 没有变化就不重画
            if case .detail(let id) = page, !latest.accounts.contains(where: { $0.id == id }) { page = .home }
        } catch {
            if status == nil { problem = error.localizedDescription }
        }
    }

    func countSync() async {
        guard run == nil, status?.signedIn == true else { return }
        let latest = try? await Script.json(Counts.self, ["sync", "--dry-run", "--json"])
        if latest != counts { counts = latest }
    }

    // 每个账号固定一种颜色，按出现顺序分配
    private func assignColors(_ accounts: [Account]) {
        var next = colors
        for a in accounts where !a.isGateway && next[a.id] == nil {
            let used = Set(accounts.compactMap { next[$0.id] })
            next[a.id] = Theme.accounts.indices.first { !used.contains($0) } ?? next.count % Theme.accounts.count
        }
        if next != colors {
            colors = next
            UserDefaults.standard.set(next, forKey: "colors")
        }
    }

    func color(_ account: Account?) -> NSColor {
        guard let account, !account.isGateway else { return Theme.gateway }
        return Theme.accounts[(colors[account.id] ?? 0) % Theme.accounts.count]
    }

    func show(_ next: Page) {
        (page, open, toast, problem) = (next, nil, nil, nil)
    }

    func toggle(_ account: Account) {
        (toast, problem, openCounts) = (nil, nil, nil)
        if open == account.id { open = nil; return }
        open = account.id
        Task {
            let found = try? await Script.json(Counts.self, ["use", account.id, "--dry-run", "--json"])
            if open == account.id { openCounts = found }
        }
    }

    func use(_ account: Account) {
        start(Job(.use, "正在切换到\(account.name)", ["use", account.id], account: account,
                  syncs: !account.isGateway || account.share))
    }

    func add() { start(Job(.add, "正在打开登录页", ["add"], account: status?.active)) }

    func sync() { start(Job(.sync, "正在同步会话", ["sync"], account: status?.active)) }

    func start(_ job: Job) {
        guard run == nil, !saving else { return }
        (run, failure, toast, problem, open) = (job, nil, nil, nil, nil)
        Task {
            do {
                let output = try await Script.run(job.arguments) { line in
                    guard line.hasPrefix("@step ") else { return }
                    Task { @MainActor in self.run?.reach(String(line.dropFirst(6))) }
                }
                page = .home
                if job.kind != .add { toast = Self.messages(output).joined(separator: "\n") }
            } catch {
                let output = (error as? CommandError)?.output ?? ""
                var text = error.localizedDescription
                // 还原也失败时，脚本说明了接下来怎么办，要完整显示
                let stuck = output.range(of: "⚠ 还原也失败了")
                if let stuck { text += "\n" + output[stuck.lowerBound...].replacingOccurrences(of: "@step open", with: "") }
                failure = Failure(job: job, text: text, safe: stuck == nil
                    && (text.contains("什么都没改") || output.contains("已恢复到切换前的登录状态")))
            }
            run = nil
            await refresh()
            await countSync()
        }
    }

    /// 去掉进度和没有内容的提示，把结论放在最前面。
    static func messages(_ output: String) -> [String] {
        var lines = output.split(separator: "\n").map(String.init).filter {
            !$0.hasPrefix("@step ") && !$0.hasSuffix("……") && $0 != "会话同步：新增 0 条，更新 0 条。"
        }
        if let i = lines.firstIndex(where: { $0.hasPrefix("已切换到") }) { lines.insert(lines.remove(at: i), at: 0) }
        return lines.isEmpty ? ["会话已经是最新的。"] : lines
    }

    /// 不需要重启 Claude 的小操作：改名、共享、删除。
    @discardableResult
    func save(_ arguments: [String]) async -> Bool {
        guard run == nil, !saving else { return false }
        (saving, problem) = (true, nil)
        do { _ = try await Script.run(arguments) } catch { problem = error.localizedDescription }
        saving = false
        await refresh()
        return problem == nil
    }

    func rename(_ account: Account, _ name: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? false : await save(["rename", "--", account.id, name])
    }

    func share(_ account: Account, _ on: Bool) async {
        await save(["share", account.id, on ? "on" : "off"])
        await countSync()
    }

    func remove(_ account: Account) async {
        guard await save(["remove", account.id]) else { return }
        show(.home)
        toast = "已删除\(account.name)的登录，会话还在。"
    }

    func openClaude() {
        let id = "com.anthropic.claudefordesktop"
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            problem = "没有找到 Claude 桌面端，请先安装。"
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}

// MARK: - 样式

enum Theme {
    static let accounts = [0x2447C8, 0xB4470F, 0x7A3E9D, 0x1F6B52, 0xA62B5B, 0x6B5A10].map(rgb)
    static let gateway = rgb(0x4A5560)
    static let panel = pair(0xFFFFFF, 0x22262E), ink = pair(0x16191F, 0xF1F3F6), sub = pair(0x5D6470, 0xA9B0BC)
    static let line = pair(0xE1E4E9, 0x383E49), button = pair(0xECEEF2, 0x383E49), raised = pair(0xF4F5F8, 0x2C313B)
    static let field = pair(0xFFFFFF, 0x1A1E25), danger = pair(0xB3261E, 0xFF9A92)
    static let okInk = pair(0x0D5B40, 0xA5E3C8), okFill = pair(0xE3F3EC, 0x173A2E)
    static let warnInk = pair(0x8A4300, 0xFFC27D), warnFill = pair(0xFFF0DC, 0x43301A)

    static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    private static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) })
    }
}

struct FilledButton: ButtonStyle {
    var fill = Theme.button
    var ink = Theme.ink
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.medium).lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 40)
            .foregroundStyle(ink)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
    }
}

/// 只有图标的按钮，点击区域比图标大。
struct IconButton: View {
    let symbol: String
    let label: String
    var ink = Theme.sub
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(ink)
                .frame(width: 40, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct Badge: View {
    let mark: String
    let color: NSColor
    var size: CGFloat = 34

    var body: some View {
        Text(mark).font(.system(size: size * 0.47, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.27).fill(Color(nsColor: color)))
            .accessibilityHidden(true)
    }
}

struct Strip: View {
    let text: String
    var symbol: String?
    var ink = Theme.okInk
    var fill = Theme.okFill

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbol { Image(systemName: symbol).fontWeight(.semibold).accessibilityHidden(true) }
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13)).foregroundStyle(ink)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 8).fill(fill))
    }

    static func warning(_ text: String) -> Strip {
        Strip(text: text, symbol: "exclamationmark.triangle", ink: Theme.warnInk, fill: Theme.warnFill)
    }
}

struct Title: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
    }
}

struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
    }
}

struct NameField: View {
    @Binding var text: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("账号名称").font(.system(size: 13))
            TextField("比如：工作号", text: $text)
                .textFieldStyle(.plain).font(.system(size: 15)).focused($focused).onSubmit(submit)
                .padding(.horizontal, 12).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.field))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(focused ? Color.accentColor : Theme.sub, lineWidth: focused ? 2 : 1))
                .accessibilityLabel("账号名称")
        }
    }
}

struct SwitchRow: View {
    let title: String
    var note: String?
    @Binding var on: Bool

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note {
                    Text(note).font(.system(size: 12)).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: $on).toggleStyle(.switch).labelsHidden().tint(Color(nsColor: Theme.accounts[3]))
        }
    }
}

// MARK: - 面板

struct Panel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .font(.system(size: 14)).foregroundStyle(Theme.ink)
            .frame(width: 360)
            .background(Theme.panel)
    }

    @ViewBuilder private var content: some View {
        if let job = model.run {
            RunningView(job: job, color: Color(nsColor: model.color(job.account)))
        } else if let failure = model.failure {
            FailedView(failure: failure, model: model)
        } else if let status = model.status {
            pages(status)
        } else if let problem = model.problem {
            Strip.warning(problem).padding(20)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(40)
        }
    }

    @ViewBuilder private func pages(_ status: Status) -> some View {
        if model.page == .settings {
            Header(title: "设置", model: model)
            SettingsView(model: model)
        } else if status.adding && !status.signedIn {
            AddView(stage: 1, status: status, model: model)
        } else if let active = status.active, status.adding, !active.named, !model.laterNaming {
            AddView(stage: 2, status: status, model: model)
        } else if status.accounts.isEmpty {
            EmptyStateView(model: model)
        } else {
            switch model.page {
            case .add:
                Header(title: "添加账号", model: model)
                AddView(stage: 0, status: status, model: model)
            case .sync:
                Header(title: "同步会话", model: model)
                SyncView(status: status, model: model)
            case .detail(let id):
                if let account = status.accounts.first(where: { $0.id == id }) {
                    Header(title: account.name, model: model)
                    DetailView(account: account, model: model).id(id)
                }
            default: HomeView(status: status, model: model)
            }
        }
    }
}

struct Header: View {
    let title: String
    @ObservedObject var model: Model

    var body: some View {
        HStack(spacing: 0) {
            Button { model.show(.home) } label: {
                Image(systemName: "chevron.left").fontWeight(.semibold).frame(width: 44, height: 48).contentShape(Rectangle())
            }
            .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("返回")
            Text(title).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 12)
        }
        .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
}

struct HomeView: View {
    let status: Status
    @ObservedObject var model: Model

    private var others: [Account] { status.accounts.filter { !$0.active } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            currentCard
            if status.unfinished { Strip.warning("上次切换没有完成，下次操作时会先自动恢复。") }
            if let problem = model.problem { Strip.warning(problem) }
            if let toast = model.toast {
                Strip(text: toast, symbol: toast.contains("⚠") ? nil : "checkmark",
                      ink: toast.contains("⚠") ? Theme.warnInk : Theme.okInk,
                      fill: toast.contains("⚠") ? Theme.warnFill : Theme.okFill)
            }
        }
        .padding([.horizontal, .top], 10)
        if !others.isEmpty {
            Text("切换到").font(.system(size: 12)).foregroundStyle(Theme.sub).padding(.leading, 20).padding(.top, 14)
        }
        VStack(spacing: 2) {
            ForEach(others) { AccountRow(account: $0, model: model) }
            addButton
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        footer
    }

    @ViewBuilder private var currentCard: some View {
        let account = status.active
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(account == nil ? "没有在用的账号" : "正在使用").font(.system(size: 12))
                Text(account?.name ?? "Claude 没有登录").font(.system(size: 24, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.65)
                Text([account?.detail, status.claudeRunning ? "Claude 运行中" : "Claude 没有打开"]
                    .compactMap { $0 }.joined(separator: " · ")).font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let account {
                if account.named {
                    IconButton(symbol: "ellipsis", label: "\(account.name)的设置", ink: .white) { model.show(.detail(account.id)) }
                } else {
                    Button("起名") { model.show(.detail(account.id)) }
                        .buttonStyle(FilledButton(fill: .white, ink: Color(nsColor: model.color(account)))).frame(width: 60)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: model.color(account))))
    }

    private var addButton: some View {
        Button { model.show(.add) } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus").foregroundStyle(Theme.sub).frame(width: 34, height: 34)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.sub, style: .init(lineWidth: 1, dash: [3, 3])))
                Text("添加账号")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 48).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 0) {
            if status.signedIn && status.accounts.count > 1 {
                Button {
                    if model.counts?.total == 0 { model.toast = "会话已经是最新的，不用同步。" } else { model.show(.sync) }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("同步会话")
                        if let n = model.counts?.total {
                            Text(n == 0 ? "已是最新" : "可同步 \(n) 个").font(.system(size: 12)).foregroundStyle(Theme.sub)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(model.counts == nil)
            }
            Spacer(minLength: 0)
            IconButton(symbol: "slider.horizontal.3", label: "设置") { model.show(.settings) }
        }
        .padding(.horizontal, 10).padding(.vertical, 2)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }
}

struct AccountRow: View {
    let account: Account
    @ObservedObject var model: Model
    @State private var hovering = false

    private var open: Bool { model.open == account.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button { model.toggle(account) } label: {
                    HStack(spacing: 12) {
                        Badge(mark: account.mark, color: model.color(account))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(account.name).fontWeight(.medium).lineLimit(1)
                            Text(account.detail).font(.system(size: 12)).lineLimit(1)
                                .foregroundStyle(account.problem == nil ? Theme.sub : Theme.warnInk)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 10).frame(minHeight: 54).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!account.saved)
                .accessibilityLabel("切换到\(account.name)，\(account.detail)")
                IconButton(symbol: "ellipsis", label: "\(account.name)的设置") { model.show(.detail(account.id)) }
            }
            if open { confirm }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(open || (hovering && account.saved) ? Theme.raised : .clear))
        .onHover { hovering = $0 }
    }

    private var confirm: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if account.problem != nil {
                    Text("现在切过去会连不上，请先启动网关。").foregroundStyle(Theme.warnInk)
                }
                Text("Claude 会重启，正在运行的会话会中断。")
                Text(syncText).foregroundStyle(Theme.sub)
            }
            .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).padding(.leading, 46)
            HStack(spacing: 8) {
                Button("取消") { model.open = nil }.buttonStyle(FilledButton()).frame(width: 100)
                    .keyboardShortcut(.cancelAction)
                Button(account.problem == nil ? "重启并切换" : "仍要切换") { model.use(account) }
                    .buttonStyle(FilledButton(fill: Color(nsColor: model.color(account)), ink: .white))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
    }

    private var syncText: String {
        if account.isGateway && !account.share { return "会话和订阅账号各自独立，不会同步。" }
        guard let counts = model.openCounts else { return "正在统计要同步的会话…" }
        return counts.total == 0 ? "会话已经是最新的。" : "会顺便同步 \(counts.total) 个会话，已有的不会少。"
    }
}

struct RunningView: View {
    let job: Job
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Title(job.title)
                Note("完成前请不要手动打开 Claude。如果它弹窗询问，请选择退出。")
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(job.steps.enumerated()), id: \.element) { i, key in row(i, job.text(key)) }
            }
        }
        .padding(24)
    }

    private func row(_ i: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if i < job.step {
                    Circle().fill(color)
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                } else if i == job.step {
                    ProgressView().controlSize(.small)
                } else {
                    Circle().strokeBorder(Theme.sub.opacity(0.6), lineWidth: 1.5)
                }
            }
            .frame(width: 20, height: 20)
            Text(text).fontWeight(i == job.step ? .semibold : .regular).foregroundStyle(i > job.step ? Theme.sub : Theme.ink)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text + (i < job.step ? "，已完成" : i == job.step ? "，进行中" : "，未开始"))
    }
}

struct FailedView: View {
    let failure: Failure
    @ObservedObject var model: Model

    private var title: String {
        let what = [Job.Kind.use: "没有切换", .add: "没有打开登录页", .sync: "没有同步"][failure.job.kind] ?? ""
        guard failure.safe, let active = model.status?.active else { return what }
        return "\(what)，仍在用\(active.name)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Title(title)
            Text(failure.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if failure.safe { Strip(text: "登录和会话都没有改动。") }
            HStack(spacing: 8) {
                Button("返回") {
                    model.failure = nil
                    model.show(.home)
                }
                .buttonStyle(FilledButton()).frame(width: 100).keyboardShortcut(.cancelAction)
                Button("再试一次") {
                    var job = failure.job
                    job.step = 0
                    model.start(job)
                }
                .buttonStyle(FilledButton(fill: Color(nsColor: model.color(failure.job.account)), ink: .white))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}

/// 添加账号的三步：0 开始前，1 等待登录，2 起名。
struct AddView: View {
    let stage: Int
    let status: Status
    @ObservedObject var model: Model
    @State private var draft = ""

    private var hasGateway: Bool { status.accounts.contains(where: \.isGateway) }
    private var previous: Account? { status.accounts.first { $0.id == status.previous } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if stage > 0 { Title("添加账号") }
            step(0, status.active.map { stage == 0 ? "保存\($0.name)的登录" : "保存原来的登录" } ?? "保存原来的登录",
                 "Claude 会重启，正在运行的会话会中断。")
            step(1, "在 Claude 里登录新账号", hasGateway ? "如果让你选择，请选 Claude 账号，不要选网关。" : "像平时一样登录就行。")
            step(2, "给新账号起个名字", "名字只在这里显示，方便你区分。")
            if let problem = model.problem { Strip.warning(problem) }
            actions
        }
        .padding(24)
    }

    private func step(_ i: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if i < stage { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) } else { Text("\(i + 1)") }
            }
            .font(.system(size: 13, weight: .semibold)).frame(width: 24, height: 24)
            .foregroundStyle(i == stage ? Theme.panel : Theme.ink)
            .background(Circle().fill(i == stage ? Theme.ink : Theme.button))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold).foregroundStyle(i == stage || stage == 0 ? Theme.ink : Theme.sub)
                    .frame(minHeight: 24)
                if i >= stage { Note(text) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var actions: some View {
        switch stage {
        case 0:
            Strip(text: "不要在 Claude 里点“退出登录”，那会让已保存的登录失效。", ink: Theme.warnInk, fill: Theme.warnFill)
            Button("重启 Claude 并登录") { model.add() }
                .buttonStyle(FilledButton(fill: Theme.ink, ink: Theme.panel)).keyboardShortcut(.defaultAction)
        case 1:
            Strip(text: "正在等你登录。登录后再打开这里，就能给新账号起名。", ink: Theme.ink, fill: Theme.button)
            if let previous {
                Button("不加了，切回\(previous.name)") { model.use(previous) }.buttonStyle(FilledButton())
            }
        default:
            NameField(text: $draft, submit: save)
            HStack(spacing: 8) {
                Button("以后再说") { model.laterNaming = true }.buttonStyle(FilledButton()).frame(width: 100)
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(FilledButton(fill: Color(nsColor: model.color(status.active)), ink: .white))
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func save() {
        guard let account = status.active else { return }
        Task {
            guard await model.rename(account, draft) else { return }
            model.show(.home)
            await model.countSync()
            let waiting = model.counts?.total ?? 0
            model.toast = "已添加\(draft.trimmingCharacters(in: .whitespaces))。"
                + (waiting > 0 ? "点下面的“同步会话”，可以带来 \(waiting) 个会话。" : "")
        }
    }
}

struct SyncView: View {
    let status: Status
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Title("把 \(model.counts?.total ?? 0) 个会话同步到\(status.active?.name ?? "当前账号")")
            VStack(spacing: 10) {
                ForEach(status.accounts.filter { model.counts?.sources[$0.id] != nil }) { a in
                    HStack(spacing: 12) {
                        Badge(mark: a.mark, color: model.color(a), size: 28)
                        Text(a.name).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(model.counts?.sources[a.id] ?? 0) 个").font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                }
            }
            Note("只增加和更新，不删除会话。切换账号时会自动同步，不用每次点这里。")
            Text("Claude 会重启，正在运行的会话会中断。").fixedSize(horizontal: false, vertical: true)
            Button("重启并同步") { model.sync() }
                .buttonStyle(FilledButton(fill: Color(nsColor: model.color(status.active)), ink: .white))
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
    }
}

struct DetailView: View {
    let account: Account
    @ObservedObject var model: Model
    @State private var draft: String
    @State private var sure = false

    init(account: Account, model: Model) {
        (self.account, self.model) = (account, model)
        _draft = State(initialValue: account.named ? account.label : "")
    }

    private var name: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var changed: Bool { !name.isEmpty && !(account.named && name == account.label) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !account.isGateway {
                NameField(text: $draft, submit: save)
                if changed {
                    Button("保存名称", action: save)
                        .buttonStyle(FilledButton(fill: Color(nsColor: model.color(account)), ink: .white))
                }
            }
            if let problem = model.problem { Strip.warning(problem) }
            SwitchRow(title: account.isGateway ? "和订阅账号互相同步会话" : "把会话同步给其他账号",
                      note: account.isGateway ? "打开后，切换时两边的会话会互相补上。" : "关掉后，这里的会话不会出现在别的账号里。",
                      on: Binding(get: { account.share }, set: { on in Task { await model.share(account, on) } }))
                .disabled(!account.saved)
            Theme.line.frame(height: 1)
            Note(removeText)
            if !account.isGateway && !account.current {
                Button(sure ? "确认删除登录" : "删除登录") {
                    if sure { Task { await model.remove(account) } } else { sure = true }
                }
                .buttonStyle(FilledButton(fill: sure ? Color(nsColor: Theme.rgb(0xB3261E)) : Theme.button,
                                          ink: sure ? .white : Theme.danger))
            }
        }
        .padding(24)
    }

    private var removeText: String {
        if account.isGateway { return "网关是在 Claude 里配置的，要删除请到 Claude 里操作。" }
        if account.current {
            return account.active ? "正在使用的账号不能删除，请先切换到别的账号。" : "Claude 里还登录着这个账号，不能删除。请先切换到别的订阅账号。"
        }
        return "删除登录后，再用这个账号需要重新登录。会话不会删除。"
    }

    private func save() {
        guard changed else { return }
        Task { if await model.rename(account, draft) { model.show(.home) } }
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model
    @State private var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchRow(title: "开机时启动", on: Binding(get: { atLogin }, set: set))
            if let problem = model.problem { Strip.warning(problem) }
            Theme.line.frame(height: 1)
            Note("登录信息只保存在这台 Mac 上，不会上传。")
            Button("退出 Claude Switch") { NSApp.terminate(nil) }.buttonStyle(FilledButton())
        }
        .padding(24)
    }

    private func set(_ on: Bool) {
        model.problem = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            model.problem = "没有设置成功：\(error.localizedDescription)"
        }
        atLogin = SMAppService.mainApp.status == .enabled
    }
}

struct EmptyStateView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Title("先在 Claude 里登录")
            Text("登录后，这个账号会自动出现在这里。之后就能添加第二个账号，来回切换不用重新登录。")
                .foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
            if let problem = model.problem { Strip.warning(problem) }
            Button("打开 Claude") { model.openClaude() }
                .buttonStyle(FilledButton(fill: Theme.ink, ink: Theme.panel)).padding(.top, 8)
            Button("设置") { model.show(.settings) }.buttonStyle(FilledButton())
        }
        .padding(24)
    }
}

/// 菜单栏图标：当前账号的首字和颜色；切换中是双向箭头，没登录时是双人图标。
struct MenuBarIcon: View {
    @ObservedObject var model: Model

    var body: some View {
        if model.run != nil {
            Image(systemName: "arrow.left.arrow.right").accessibilityLabel("Claude Switch，正在切换")
        } else if let active = model.status?.active {
            Image(nsImage: Self.tile(active.mark, model.color(active)))
                .accessibilityLabel("Claude Switch，正在使用\(active.name)")
        } else {
            Image(systemName: "person.2").accessibilityLabel("Claude Switch")
        }
    }

    static func tile(_ mark: String, _ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { box in
            color.setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            let text = NSAttributedString(string: mark, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white])
            let size = text.size()
            text.draw(at: NSPoint(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2))
            return true
        }
        image.isTemplate = false
        return image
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
        Model.shared.start()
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
        Model.shared.run == nil ? .terminateNow : .terminateCancel  // 切换中途不退出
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
            MenuBarIcon(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif

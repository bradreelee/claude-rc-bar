import Cocoa

// MARK: - Localization

/// The menu follows the first preferred system language: Korean if it is Korean, English otherwise.
let isKorean = Locale.preferredLanguages.first?.hasPrefix("ko") ?? false

func L(_ en: String, _ ko: String) -> String { isKorean ? ko : en }

// MARK: - Locations

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let supportDir = home + "/Library/Application Support/ClaudeRCBar"
    static let configFile = supportDir + "/config.json"
    static let logDir = home + "/Library/Logs/ClaudeRCBar"
    static let launchAgent = home + "/Library/LaunchAgents/local.claude-rc-bar.plist"
    static let claudeJSON = home + "/.claude.json"
    static let projectsDir = home + "/.claude/projects"
    static let keepAwakeMarker = supportDir + "/keepawake.on"
    static let failSafeAgent = home + "/Library/LaunchAgents/local.claude-rc-bar.failsafe.plist"
    static let sudoersFile = "/etc/sudoers.d/claude-rc-bar"
}

struct Config: Codable {
    var paths: [String]
    var keepAwake: Bool

    init(paths: [String] = [], keepAwake: Bool = false) {
        self.paths = paths
        self.keepAwake = keepAwake
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paths = try c.decode([String].self, forKey: .paths)
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? false
    }
}

func loadConfig() -> Config {
    guard let data = FileManager.default.contents(atPath: Paths.configFile),
          let config = try? JSONDecoder().decode(Config.self, from: data) else {
        return Config()
    }
    return config
}

func saveConfig(_ config: Config) {
    try? FileManager.default.createDirectory(atPath: Paths.supportDir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    if let data = try? encoder.encode(config) {
        FileManager.default.createFile(atPath: Paths.configFile, contents: data)
    }
}

// MARK: - Shell

@discardableResult
func shell(_ command: String) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-lc", command]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// Runs a command in a new Terminal window, for steps a person has to answer (login, folder trust).
func runInTerminal(_ command: String) {
    let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
    NSAppleScript(source: script)?.executeAndReturnError(nil)
}

func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func displayName(_ path: String) -> String {
    (path as NSString).lastPathComponent
}

// MARK: - Claude state

/// Whether the folder, or one of its parents, is trusted in `~/.claude.json`.
/// In an untrusted folder `claude rc` waits on a y/N prompt, so the app checks before starting it.
func isTrusted(_ path: String) -> Bool {
    guard let data = FileManager.default.contents(atPath: Paths.claudeJSON),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let projects = json["projects"] as? [String: Any] else { return false }
    var current = path
    while current.count > 1 {
        if let entry = projects[current] as? [String: Any], entry["hasTrustDialogAccepted"] as? Bool == true {
            return true
        }
        current = (current as NSString).deletingLastPathComponent
    }
    return false
}

func isLoggedIn() -> Bool {
    shell("claude auth status 2>/dev/null").contains("\"loggedIn\": true")
}

/// `claude rc` processes this app did not start (for example one run by hand in Terminal), by folder.
func externalRCProcesses() -> [String: Int32] {
    let out = shell("for p in $(pgrep -f '^claude (rc|remote-control)'); do printf '%s\\t%s\\n' $p \"$(lsof -a -p $p -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')\"; done")
    var result: [String: Int32] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
        if parts.count == 2, let pid = Int32(parts[0]) { result[parts[1]] = pid }
    }
    return result
}

// MARK: - Folder suggestions from conversation history

struct Suggestion {
    let path: String
    let sessions: Int
    let lastUsed: Date
}

/// Reads the working directory (`cwd`) from the start of every `~/.claude/projects/*/*.jsonl` conversation,
/// counts conversations per folder and sorts by last use.
/// Skips worktrees, the Claude app's temporary folders and folders that no longer exist.
func computeSuggestions() -> [Suggestion] {
    let fm = FileManager.default
    var counts: [String: Int] = [:]
    var lastUsed: [String: Date] = [:]
    let projectDirs = (try? fm.contentsOfDirectory(atPath: Paths.projectsDir)) ?? []
    for dir in projectDirs {
        let dirPath = Paths.projectsDir + "/" + dir
        let files = ((try? fm.contentsOfDirectory(atPath: dirPath)) ?? []).filter { $0.hasSuffix(".jsonl") }
        for file in files {
            let filePath = dirPath + "/" + file
            guard let handle = FileHandle(forReadingAtPath: filePath) else { continue }
            let head = handle.readData(ofLength: 64 * 1024)
            try? handle.close()
            let text = String(decoding: head, as: UTF8.self)
            guard let range = text.range(of: "\"cwd\":\"") else { continue }
            let rest = text[range.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { continue }
            let cwd = String(rest[..<end]).replacingOccurrences(of: "\\/", with: "/")
            counts[cwd, default: 0] += 1
            let modified = (try? fm.attributesOfItem(atPath: filePath)[.modificationDate] as? Date) ?? .distantPast
            if modified > lastUsed[cwd] ?? .distantPast { lastUsed[cwd] = modified }
        }
    }
    var isDir: ObjCBool = false
    return counts.compactMap { path, n -> Suggestion? in
        if path.contains("/.claude/worktrees/") || path.contains("/Library/Application Support/") || path == Paths.home { return nil }
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return Suggestion(path: path, sessions: n, lastUsed: lastUsed[path] ?? .distantPast)
    }
    .sorted { $0.lastUsed > $1.lastUsed }
}

// MARK: - One claude rc process per folder

enum RCState {
    case stopped
    case starting
    case connected(sessions: Int)
    case reconnecting
    case waitingRestart(Date)
    case external(pid: Int32)
    case needsTrust
    case needsLogin
    case failed(String)

    var label: String {
        switch self {
        case .stopped: return L("Off", "꺼짐")
        case .starting: return L("Connecting…", "연결 중…")
        case .connected(let n):
            return n > 0 ? L("Connected · \(n) session\(n == 1 ? "" : "s")", "연결됨 · 세션 \(n)개") : L("Connected", "연결됨")
        case .reconnecting: return L("Reconnecting…", "다시 연결 중…")
        case .waitingRestart(let at):
            let s = max(0, Int(at.timeIntervalSinceNow))
            return L("Exited · restarting in \(s)s", "종료됨 · \(s)초 뒤 재시작")
        case .external(let pid): return L("Running in Terminal (pid \(pid))", "터미널에서 실행 중 (pid \(pid))")
        case .needsTrust: return L("Folder not trusted", "폴더 신뢰 필요")
        case .needsLogin: return L("Login required", "로그인 필요")
        case .failed(let msg): return L("Error · ", "오류 · ") + msg
        }
    }

    var dot: String {
        switch self {
        case .connected, .external: return "🟢"
        case .starting, .reconnecting, .waitingRestart: return "🟡"
        case .stopped: return "⚪️"
        case .needsTrust, .needsLogin, .failed: return "🔴"
        }
    }

    var isUp: Bool {
        switch self {
        case .connected, .external: return true
        default: return false
        }
    }
}

final class RCRunner {
    let path: String
    private(set) var state: RCState = .stopped
    private(set) var environmentURL: URL?
    private var process: Process?
    private var userStopped = true
    private var restartAttempts = 0
    private var restartTimer: Timer?
    private var logHandle: FileHandle?
    var onChange: (() -> Void)?

    init(path: String) { self.path = path }

    var logPath: String { Paths.logDir + "/" + displayName(path) + ".log" }

    func start(loggedIn: Bool, external: Int32?) {
        userStopped = false
        restartTimer?.invalidate()
        if let pid = external { set(.external(pid: pid)); return }
        guard process == nil else { return }
        guard loggedIn else { set(.needsLogin); return }
        guard isTrusted(path) else { set(.needsTrust); return }
        launch()
    }

    func stop() {
        userStopped = true
        restartTimer?.invalidate()
        restartAttempts = 0
        if case .external(let pid) = state { kill(pid, SIGTERM) }
        process?.terminate()
        process = nil
        set(.stopped)
    }

    private func launch() {
        try? FileManager.default.createDirectory(atPath: Paths.logDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        logHandle = FileHandle(forWritingAtPath: logPath)

        // A login (-l) and interactive (-i) shell loads ~/.zprofile and ~/.zshrc, so PATH, nvm and the like
        // are set up the way they are in Terminal. Without it, remote sessions cannot find node, npm, etc.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lic", "cd \(shellQuote(path)) && exec claude remote-control --spawn=same-dir"]
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.exited(process: proc) }
        }
        do {
            try p.run()
            process = p
            set(.starting)
        } catch {
            set(.failed(error.localizedDescription))
        }
    }

    private func consume(_ data: Data) {
        logHandle?.write(data)
        let text = stripANSI(String(decoding: data, as: UTF8.self))
        if let env = text.firstMatch(of: /environment=(env_[A-Za-z0-9]+)/) {
            environmentURL = URL(string: "https://claude.ai/code?environment=\(env.1)")
        }
        let sessions = text.matches(of: /Capacity: (\d+)\//).last.flatMap { Int($0.1) }
        let lastConnected = text.range(of: "Connected", options: .backwards)?.lowerBound
        let lastProblem = ["Reconnecting", "Connecting", "Disconnected"]
            .compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
        if let c = lastConnected, lastProblem.map({ c > $0 }) ?? true {
            restartAttempts = 0
            set(.connected(sessions: sessions ?? currentSessions))
        } else if lastProblem != nil {
            set(.reconnecting)
        } else if let sessions, case .connected = state {
            set(.connected(sessions: sessions))
        }
        if text.contains("must be logged in") { set(.needsLogin) }
    }

    private var currentSessions: Int {
        if case .connected(let n) = state { return n }
        return 0
    }

    private func exited(process exitedProcess: Process) {
        guard exitedProcess === process else { return }
        process = nil
        try? logHandle?.close()
        logHandle = nil
        if userStopped { set(.stopped); return }
        if case .needsLogin = state { return }
        // Back off so a brief network outage does not turn into a restart loop.
        let delays: [TimeInterval] = [5, 15, 30, 60, 120, 300]
        let delay = delays[min(restartAttempts, delays.count - 1)]
        restartAttempts += 1
        set(.waitingRestart(Date().addingTimeInterval(delay)))
        restartTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, !self.userStopped else { return }
            if !isTrusted(self.path) { self.set(.needsTrust); return }
            self.launch()
        }
    }

    /// Notices when a `claude rc` started in Terminal goes away, and takes over the folder.
    func refreshExternal(_ externals: [String: Int32], loggedIn: Bool) {
        if case .external = state, externals[path] == nil, !userStopped {
            set(.stopped)
            start(loggedIn: loggedIn, external: nil)
        }
    }

    private func set(_ newState: RCState) {
        state = newState
        onChange?()
    }
}

private let ansiPattern = try! NSRegularExpression(pattern: "\u{1B}\\][^\u{07}]*\u{07}|\u{1B}\\[[0-9;?]*[A-Za-z]")

func stripANSI(_ s: String) -> String {
    ansiPattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
}

// MARK: - Launch at login (LaunchAgent)

enum LoginItem {
    static var isEnabled: Bool { FileManager.default.fileExists(atPath: Paths.launchAgent) }

    /// Homebrew installs into a versioned Cellar folder that disappears on upgrade.
    /// Point the LaunchAgent at the stable `opt` symlink instead.
    static var appPath: String {
        Bundle.main.bundlePath.replacingOccurrences(of: #"/Cellar/([^/]+)/[^/]+/"#, with: "/opt/$1/", options: .regularExpression)
    }

    /// When installed with Homebrew, link the app into ~/Applications so Spotlight and Launchpad find it.
    /// The Homebrew formula cannot write to the home folder, but the running app can.
    /// Leaves anything already at that path alone unless it is a link of ours.
    static func linkIntoApplications() {
        guard Bundle.main.bundlePath.contains("/Cellar/") else { return }
        let fm = FileManager.default
        let dir = Paths.home + "/Applications"
        let link = dir + "/" + (appPath as NSString).lastPathComponent
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link) {
            if existing == appPath { return }
            try? fm.removeItem(atPath: link)
        } else if fm.fileExists(atPath: link) {
            return
        }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: appPath)
    }

    static func set(_ enabled: Bool) {
        if !enabled {
            try? FileManager.default.removeItem(atPath: Paths.launchAgent)
            return
        }
        let plist: [String: Any] = [
            "Label": "local.claude-rc-bar",
            "ProgramArguments": ["/usr/bin/open", "-a", appPath],
            "RunAtLoad": true,
        ]
        try? FileManager.default.createDirectory(atPath: (Paths.launchAgent as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            FileManager.default.createFile(atPath: Paths.launchAgent, contents: data)
        }
    }
}

// MARK: - Stay awake with the lid closed
//
// What testing showed:
// 1. Power assertions (caffeinate, IOPMAssertion) do not stop clamshell sleep. Without an external display
//    the Mac slept 1–3 seconds after the lid closed. Only `pmset -a disablesleep 1` prevents it.
// 2. That setting outlives the app. Left on in a bag, the Mac never sleeps and heats up.
//    So a separate fail-safe LaunchAgent turns sleep back on if the app turned it off and is gone.
// 3. pmset needs root. A sudoers file allowing just those two commands without a password is installed once.

enum KeepAwake {
    static var isHelperInstalled: Bool {
        FileManager.default.fileExists(atPath: Paths.sudoersFile)
    }

    /// Asks for an administrator password once and installs the sudoers file, after `visudo` checks it.
    static func installHelper() -> Bool {
        let rule = "\(NSUserName()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n"
        let tmp = NSTemporaryDirectory() + "claude-rc-bar.sudoers"
        FileManager.default.createFile(atPath: tmp, contents: Data(rule.utf8))
        let cmd = "/usr/sbin/visudo -cf \(shellQuote(tmp)) && /usr/bin/install -m 0440 -o root -g wheel \(shellQuote(tmp)) \(Paths.sudoersFile)"
        let prompt = L(
            "To keep your Mac awake with the lid closed, Claude RC needs to run two commands that turn sleep off and on without asking for a password.",
            "Claude RC가 뚜껑을 닫아도 Mac을 깨워 두려면, 잠자기를 끄고 켜는 명령 두 개만 비밀번호 없이 실행하도록 허용해야 합니다."
        )
        let script = "do shell script \"\(cmd.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges with prompt \"\(prompt)\""
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        try? FileManager.default.removeItem(atPath: tmp)
        return error == nil && isHelperInstalled
    }

    /// Whether macOS is actually refusing to sleep right now, read from pmset rather than app state.
    static var isSleepDisabled: Bool {
        shell("pmset -g | grep SleepDisabled").contains("1")
    }

    @discardableResult
    static func apply(_ on: Bool) -> Bool {
        shell("sudo -n /usr/bin/pmset -a disablesleep \(on ? 1 : 0) && echo ok").contains("ok")
    }

    /// Every 10 seconds: if the marker exists (this app turned sleep off) and the app is not running, turn sleep back on.
    /// Only acts on the marker, so values set by other apps are left alone.
    static func installFailSafe() {
        let script = """
        M="\(Paths.keepAwakeMarker)"; [ -f "$M" ] || exit 0; /usr/bin/pgrep -x ClaudeRC >/dev/null && exit 0; /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0 && /bin/rm -f "$M"
        """
        let plist: [String: Any] = [
            "Label": "local.claude-rc-bar.failsafe",
            "ProgramArguments": ["/bin/sh", "-c", script],
            "StartInterval": 10,
            "RunAtLoad": true,
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        if FileManager.default.contents(atPath: Paths.failSafeAgent) == data {
            shell("launchctl print gui/$(id -u)/local.claude-rc-bar.failsafe >/dev/null 2>&1 || launchctl bootstrap gui/$(id -u) \(shellQuote(Paths.failSafeAgent))")
            return
        }
        FileManager.default.createFile(atPath: Paths.failSafeAgent, contents: data)
        shell("launchctl bootout gui/$(id -u)/local.claude-rc-bar.failsafe 2>/dev/null; launchctl bootstrap gui/$(id -u) \(shellQuote(Paths.failSafeAgent))")
    }

    static func setMarker(_ on: Bool) {
        if on {
            try? FileManager.default.createDirectory(atPath: Paths.supportDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: Paths.keepAwakeMarker, contents: nil)
        } else {
            try? FileManager.default.removeItem(atPath: Paths.keepAwakeMarker)
        }
    }

    /// Turned off when running on battery at or below this level, so a Mac in a bag does not drain or overheat.
    static let lowBatteryPercent = 20

    static func onLowBattery() -> Bool {
        let out = shell("pmset -g batt")
        guard out.contains("Battery Power"),
              let m = out.firstMatch(of: /(\d+)%/), let pct = Int(m.1) else { return false }
        return pct <= lowBatteryPercent
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var config = loadConfig()
    private var runners: [String: RCRunner] = [:]
    private var loggedIn = false
    private var suggestions: [Suggestion] = []
    private var pollTimer: Timer?
    /// Whether macOS is refusing to sleep (pmset value). Drives the ☕ in the menu bar.
    private var sleepDisabled = false
    private var awakeNote: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // First run: launch at login is on by default. Later runs rewrite it, in case the app moved.
        if !FileManager.default.fileExists(atPath: Paths.configFile) {
            LoginItem.set(true)
            saveConfig(config)
        } else if LoginItem.isEnabled {
            LoginItem.set(true)
        }
        LoginItem.linkIntoApplications()
        for path in config.paths { makeRunner(path) }
        updateTitle()

        let keepAwake = config.keepAwake
        DispatchQueue.global().async {
            KeepAwake.installFailSafe()
            if keepAwake && KeepAwake.isHelperInstalled && !KeepAwake.onLowBattery() {
                KeepAwake.setMarker(true)
                KeepAwake.apply(true)
            }
            let sleepDisabled = KeepAwake.isSleepDisabled
            let loggedIn = isLoggedIn()
            let externals = externalRCProcesses()
            let suggestions = computeSuggestions()
            DispatchQueue.main.async {
                self.sleepDisabled = sleepDisabled
                self.loggedIn = loggedIn
                self.suggestions = suggestions
                for runner in self.runners.values {
                    runner.start(loggedIn: loggedIn, external: externals[runner.path])
                }
                self.updateTitle()
            }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.poll() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        for runner in runners.values { if case .external = runner.state { continue }; runner.stop() }
        // Turn sleep back on when quitting. The setting stays, so it comes back on next launch.
        if FileManager.default.fileExists(atPath: Paths.keepAwakeMarker) {
            KeepAwake.apply(false)
            KeepAwake.setMarker(false)
        }
    }

    private func poll() {
        let keepAwake = config.keepAwake
        DispatchQueue.global().async {
            var turnedOffForBattery = false
            if keepAwake {
                if KeepAwake.onLowBattery() {
                    KeepAwake.apply(false)
                    KeepAwake.setMarker(false)
                    turnedOffForBattery = true
                } else if !KeepAwake.isSleepDisabled {
                    // Another app reset the value (e.g. it ended its own keep-awake session); set it again.
                    KeepAwake.setMarker(true)
                    KeepAwake.apply(true)
                }
            }
            let sleepDisabled = KeepAwake.isSleepDisabled
            let loggedIn = isLoggedIn()
            let externals = externalRCProcesses()
            DispatchQueue.main.async {
                self.sleepDisabled = sleepDisabled
                if turnedOffForBattery {
                    self.config.keepAwake = false
                    saveConfig(self.config)
                    self.awakeNote = L("Turned off: battery at \(KeepAwake.lowBatteryPercent)% or less",
                                       "배터리가 \(KeepAwake.lowBatteryPercent)% 이하라 자동으로 껐습니다")
                }
                let wasLoggedIn = self.loggedIn
                self.loggedIn = loggedIn
                for runner in self.runners.values {
                    runner.refreshExternal(externals, loggedIn: loggedIn)
                    // Start automatically once login or folder trust has been fixed.
                    switch runner.state {
                    case .needsLogin where loggedIn && !wasLoggedIn, .needsTrust where isTrusted(runner.path):
                        runner.start(loggedIn: loggedIn, external: externals[runner.path])
                    default: break
                    }
                }
                self.updateTitle()
            }
        }
    }

    @discardableResult
    private func makeRunner(_ path: String) -> RCRunner {
        let runner = RCRunner(path: path)
        runner.onChange = { [weak self] in self?.updateTitle() }
        runners[path] = runner
        return runner
    }

    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let up = runners.values.filter { $0.state.isUp }.count
        let total = runners.count
        let hasProblem = !loggedIn && total > 0 || runners.values.contains {
            switch $0.state { case .needsTrust, .needsLogin, .failed: return true; default: return false }
        }
        let symbol = hasProblem ? "exclamationmark.triangle" : "antenna.radiowaves.left.and.right"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Claude RC")
        button.imagePosition = .imageLeading
        button.title = (total == 0 ? "" : " \(up)/\(total)") + (sleepDisabled ? " ☕" : "")
    }

    // MARK: Menu (rebuilt every time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(disabled("Claude Remote Control"))
        if !loggedIn {
            menu.addItem(item(L("🔴 Claude CLI is logged out — Log in from Terminal…", "🔴 Claude CLI 로그인 필요 — 터미널에서 로그인…"), #selector(login)))
        }
        menu.addItem(.separator())

        if config.paths.isEmpty {
            menu.addItem(disabled(L("No folders yet. Add one below.", "등록된 폴더가 없습니다. 아래에서 추가하세요.")))
        }
        for path in config.paths {
            guard let runner = runners[path] else { continue }
            let row = NSMenuItem(title: "\(runner.state.dot) \(displayName(path)) — \(runner.state.label)", action: nil, keyEquivalent: "")
            row.toolTip = path
            row.submenu = pathSubmenu(runner)
            menu.addItem(row)
        }

        menu.addItem(.separator())
        let suggestMenu = NSMenu()
        let candidates = suggestions.filter { !config.paths.contains($0.path) }.prefix(12)
        if candidates.isEmpty {
            suggestMenu.addItem(disabled(L("Nothing to suggest", "추천할 폴더가 없습니다")))
        }
        let dateFormat = DateFormatter()
        dateFormat.setLocalizedDateFormatFromTemplate("MMMd")
        for s in candidates {
            let detail = L("\(s.sessions) conversation\(s.sessions == 1 ? "" : "s") · last \(dateFormat.string(from: s.lastUsed))",
                           "대화 \(s.sessions)개 · 마지막 \(dateFormat.string(from: s.lastUsed))")
            let it = item("\(displayName(s.path))  —  \(detail)", #selector(addSuggested(_:)), path: s.path)
            it.toolTip = s.path
            suggestMenu.addItem(it)
        }
        let suggestRow = NSMenuItem(title: L("Add a folder from your Claude history", "대화 기록에서 추천 폴더 추가"), action: nil, keyEquivalent: "")
        suggestRow.submenu = suggestMenu
        menu.addItem(suggestRow)
        menu.addItem(item(L("Add a folder…", "폴더 직접 추가…"), #selector(addFolder)))

        menu.addItem(.separator())
        let awakeRow = item(L("☕ Stay awake with the lid closed", "☕ 뚜껑 닫아도 깨어 있기"), #selector(toggleKeepAwake))
        awakeRow.state = config.keepAwake ? .on : .off
        menu.addItem(awakeRow)
        let awakeStatus: String
        if let note = awakeNote {
            awakeStatus = note
        } else if config.keepAwake && !sleepDisabled {
            awakeStatus = L("Tried to turn on, but sleep is still allowed — click again", "켜려고 했지만 잠자기가 아직 허용 상태입니다 — 다시 눌러 보세요")
        } else if sleepDisabled {
            awakeStatus = L("Sleep is off now · keep the Mac plugged in", "지금 잠자기 꺼짐 · 전원 어댑터를 연결해 두세요")
        } else {
            awakeStatus = L("Sleep is allowed (closing the lid sleeps the Mac)", "지금 잠자기 허용 (뚜껑을 닫으면 잠듦)")
        }
        menu.addItem(disabled("    " + awakeStatus))

        menu.addItem(.separator())
        menu.addItem(item(L("Restart all", "모두 다시 시작"), #selector(restartAll)))
        let loginRow = item(L("Launch at login", "로그인 시 자동 실행"), #selector(toggleLoginItem))
        loginRow.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(loginRow)
        menu.addItem(item(L("Open logs folder", "로그 폴더 열기"), #selector(openLogs)))
        menu.addItem(.separator())
        menu.addItem(item(L("Quit (stops all servers)", "종료 (실행 중인 rc도 함께 끕니다)"), #selector(quit), key: "q"))

        // Refresh suggestions in the background for the next time the menu opens.
        DispatchQueue.global().async {
            let fresh = computeSuggestions()
            DispatchQueue.main.async { self.suggestions = fresh }
        }
    }

    private func pathSubmenu(_ runner: RCRunner) -> NSMenu {
        let sub = NSMenu()
        sub.addItem(disabled(runner.path))
        sub.addItem(.separator())
        switch runner.state {
        case .stopped, .failed, .needsLogin, .needsTrust, .waitingRestart:
            sub.addItem(item(L("Start", "시작"), #selector(startPath(_:)), path: runner.path))
        default:
            sub.addItem(item(L("Stop", "중지"), #selector(stopPath(_:)), path: runner.path))
            sub.addItem(item(L("Restart", "다시 시작"), #selector(restartPath(_:)), path: runner.path))
        }
        if case .needsTrust = runner.state {
            sub.addItem(item(L("Trust this folder in Terminal…", "터미널에서 폴더 신뢰하기…"), #selector(trustPath(_:)), path: runner.path))
        }
        if runner.environmentURL != nil {
            sub.addItem(item(L("Open on claude.ai", "claude.ai에서 열기"), #selector(openEnvironment(_:)), path: runner.path))
        }
        sub.addItem(item(L("Reveal in Finder", "Finder에서 열기"), #selector(revealPath(_:)), path: runner.path))
        sub.addItem(item(L("View log", "로그 보기"), #selector(openLog(_:)), path: runner.path))
        sub.addItem(.separator())
        sub.addItem(item(L("Remove from list", "목록에서 제거"), #selector(removePath(_:)), path: runner.path))
        return sub
    }

    private func item(_ title: String, _ action: Selector, key: String = "", path: String? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        it.representedObject = path
        return it
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    // MARK: Actions

    private func add(_ path: String) {
        guard !config.paths.contains(path) else { return }
        config.paths.append(path)
        saveConfig(config)
        let runner = makeRunner(path)
        DispatchQueue.global().async {
            let external = externalRCProcesses()[path]
            DispatchQueue.main.async { runner.start(loggedIn: self.loggedIn, external: external) }
        }
        updateTitle()
    }

    @objc private func addSuggested(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { add(path) }
    }

    @objc private func addFolder() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("Add", "추가")
        if panel.runModal() == .OK {
            for url in panel.urls { add(url.path) }
        }
    }

    @objc private func startPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, let runner = runners[path] else { return }
        DispatchQueue.global().async {
            let loggedIn = isLoggedIn()
            let external = externalRCProcesses()[path]
            DispatchQueue.main.async {
                self.loggedIn = loggedIn
                runner.start(loggedIn: loggedIn, external: external)
            }
        }
    }

    @objc private func stopPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        runners[path]?.stop()
    }

    @objc private func restartPath(_ sender: NSMenuItem) {
        stopPath(sender)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startPath(sender) }
    }

    @objc private func restartAll() {
        for runner in runners.values { runner.stop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            for path in self.config.paths {
                let it = NSMenuItem()
                it.representedObject = path
                self.startPath(it)
            }
        }
    }

    @objc private func removePath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        runners[path]?.stop()
        runners[path] = nil
        config.paths.removeAll { $0 == path }
        saveConfig(config)
        updateTitle()
    }

    @objc private func trustPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        // Open claude once, answer y, then /exit. The app starts the server within 30 seconds.
        let hint = L("Answer y to the trust question, then type /exit.", "신뢰 질문에 y로 답한 뒤 /exit 로 나오세요.")
        runInTerminal("cd \(shellQuote(path)) && echo \(shellQuote(hint)) && claude")
    }

    @objc private func login() {
        runInTerminal("claude auth login")
    }

    @objc private func openEnvironment(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, let url = runners[path]?.environmentURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func revealPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func openLog(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, let runner = runners[path] else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: runner.logPath))
    }

    @objc private func openLogs() {
        try? FileManager.default.createDirectory(atPath: Paths.logDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: Paths.logDir))
    }

    @objc private func toggleKeepAwake() {
        let turnOn = !config.keepAwake
        awakeNote = nil
        if turnOn && !KeepAwake.isHelperInstalled {
            NSApp.activate(ignoringOtherApps: true)
            guard KeepAwake.installHelper() else {
                awakeNote = L("Not turned on: the permission install was cancelled or failed", "권한 설치를 취소했거나 실패해서 켜지 못했습니다")
                return
            }
        }
        if turnOn && KeepAwake.onLowBattery() {
            awakeNote = L("Can't turn on: battery at \(KeepAwake.lowBatteryPercent)% or less", "배터리가 \(KeepAwake.lowBatteryPercent)% 이하라 켤 수 없습니다")
            return
        }
        config.keepAwake = turnOn
        saveConfig(config)
        DispatchQueue.global().async {
            KeepAwake.setMarker(turnOn)
            KeepAwake.apply(turnOn)
            let disabled = KeepAwake.isSleepDisabled
            DispatchQueue.main.async {
                self.sleepDisabled = disabled
                self.updateTitle()
            }
        }
    }

    @objc private func toggleLoginItem() {
        LoginItem.set(!LoginItem.isEnabled)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

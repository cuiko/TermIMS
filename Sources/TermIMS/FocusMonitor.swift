import Cocoa
import ApplicationServices
import TermIMSCore

class AXContext {
    let bundleID: String
    let pid: pid_t
    weak var monitor: FocusMonitor?
    init(_ bid: String, pid: pid_t, monitor: FocusMonitor) {
        bundleID = bid
        self.pid = pid
        self.monitor = monitor
    }
}

class FocusMonitor {
    var enabled = true
    private var observers: [String: AXObserver] = [:]
    private var elements:  [String: AXUIElement] = [:]
    private var contexts:  [String: AXContext] = [:]
    private var termDebounce: Timer?
    /// Polls herdr's socket while the frontmost terminal is hosting herdr.
    /// herdr keeps the host window title at `herdr`, so AX title/focus
    /// notifications do not fire on internal tab switches.
    private var herdrPoll: Timer?
    private var herdrPollBid: String?
    private var herdrPollTty: dev_t?
    private var lastHerdrFingerprint: String?
    /// The app the previous resolution was for. Arriving from somewhere else
    /// and moving between tabs of the app you are already in call for
    /// different answers when the focused surface cannot be identified.
    private var lastResolvedBid: String?
    /// Replaces the Accessibility-derived signals for one resolution, so an
    /// observed tab can be replayed against the live process table without
    /// having to focus it. Set only by `diagnose --title/--cwd`.
    struct SignalOverride { let title: String?; let cwd: String? }
    var signalOverride: SignalOverride?

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(activated),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(launched),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(terminated),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload),
                                               name: .rulesDidChange, object: nil)
        reload()
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        termDebounce?.invalidate()
        stopHerdrPolling()
        for bid in Array(contexts.keys) { detach(bid) }
    }

    @objc func reload() {
        let store = RuleStore.shared
        var needed = Set(store.rules.filter(\.enabled).map(\.appBundleID))
        let termRulesOn = store.terminalRules.contains(where: \.enabled)
        if termRulesOn {
            needed.formUnion(terminalBundleIDs)
        } else {
            // Terminal rules all off — drop herdr polling so a leftover timer
            // cannot keep switching via app/global defaults.
            stopHerdrPolling()
        }
        for bid in contexts.keys where !needed.contains(bid) { detach(bid) }
        for bid in needed where observers[bid] == nil { attach(bid) }
    }

    private func isTerminalWithRules(_ bid: String) -> Bool {
        terminalBundleIDs.contains(bid) && RuleStore.shared.terminalRules.contains(where: \.enabled)
    }

    private func resolveInputSource(for bid: String) -> String? {
        let store = RuleStore.shared
        let transition: SwitchPolicy.Transition =
            bid == lastResolvedBid ? .withinApp : .enteringApp
        lastResolvedBid = bid

        let result: (String?, String)
        if isTerminalWithRules(bid) {
            let action = SwitchPolicy.decide(matchTerminalRule(bid: bid, store: store),
                                             transition: transition)
            if case .use(let id) = action {
                result = (id, "terminal-rule")
            } else if case .hold = action {
                Log.debug("MATCH RESULT bid=\(bid) HOLD — focused surface undecided, keeping current source")
                return nil
            } else if let termDefault = store.terminalDefaultSourceID {
                result = (termDefault, "terminal-default")
            } else if let rule = store.rules.first(where: { $0.enabled && $0.appBundleID == bid }) {
                result = (rule.inputSourceID, "app-rule")
            } else {
                result = (store.defaultSourceID, "global-default")
            }
        } else if let rule = store.rules.first(where: { $0.enabled && $0.appBundleID == bid }) {
            result = (rule.inputSourceID, "app-rule")
        } else {
            result = (store.defaultSourceID, "global-default")
        }
        Log.debug("MATCH RESULT bid=\(bid) source=\(result.0 ?? "nil") via=\(result.1)")
        return result.0
    }

    private func matchTerminalRule(bid: String, store: RuleStore) -> SwitchPolicy.Outcome {
        Log.debug("MATCH START bid=\(bid)")
        let rules = store.terminalRules.filter(\.enabled)
        guard !rules.isEmpty else { return .noRuleApplies }

        let titleRules = rules.filter { $0.matchType == .title }
        let processRules = rules.filter { $0.matchType == .process }

        // Resolve host-tab candidates first so we know whether herdr is the
        // focused host surface (gate). Only then may we trust herdr's socket —
        // the server stays up even when Ghostty is on a non-herdr tab.
        let hostTitle = getFocusedWindowTitle(bid: bid)
        let tabInfo = getFocusedTabInfo(bid: bid)
        let host = getTerminalCandidates(bid: bid, title: hostTitle, tabInfo: tabInfo)
        var herdrPane: HerdrClient.FocusedPane?
        if hostLooksLikeHerdr(host.processes, title: hostTitle) {
            herdrPane = HerdrClient.focusedPane(tabCwd: tabInfo?.cwd, tabTty: host.tty)
            updateHerdrPolling(bid: bid, tty: host.tty, pane: herdrPane)
            guard herdrPane != nil else { return .awaitingPane }
        } else {
            stopHerdrPolling()
        }
        let candidates = herdrPane.map { [$0.candidates] } ?? host.processes
        // Prefer herdr's per-pane title; the host window title is usually
        // just "herdr" and would miss Claude-style glyph title rules.
        let titleSignal = herdrPane?.title ?? hostTitle
        let titleUnavailable = titleSignal?.isEmpty ?? true

        if !titleRules.isEmpty {
            if let title = titleSignal {
                for rule in titleRules where !rule.pattern.isEmpty {
                    if title.matches(pattern: rule.pattern) {
                        Log.debug("TITLE RULE HIT: pattern=\(rule.pattern) title=\(title) via=\(herdrPane != nil ? "herdr" : "host")")
                        return .matched(rule.inputSourceID)
                    }
                }
            }
        }

        if !processRules.isEmpty {
            let titleForLog = herdrPane?.title ?? hostTitle ?? ""
            Log.debug("PROCESS MATCH: title=\(titleForLog) candidates=\(candidates) herdr=\(herdrPane != nil) rules=\(processRules.map { "\($0.pattern)" })")

            // Per-candidate rule resolution. Multiple candidates mean we
            // couldn't narrow the focused tab to one tty (e.g. several
            // ghostty tabs in the same cwd, generic title). Apply a rule
            // only when every candidate agrees — otherwise an idle tab
            // could get mis-switched just because a *different* tab in
            // the same cwd happens to be running `claude`.
            let perSurface: [String?] = candidates.map { procs in
                processRules.first(where: { rule in
                    !rule.pattern.isEmpty &&
                    procs.contains(where: { $0.matches(pattern: rule.pattern) })
                })?.inputSourceID
            }
            let combined = SwitchPolicy.combine(perSurface, processesAvailable: herdrPane?.processesAvailable ?? true)
            // A process-rule miss does not prove that no title rule applies if
            // the terminal did not expose any usable title. Preserve that
            // uncertainty so the caller holds within the app.
            let outcome: SwitchPolicy.Outcome =
                combined == .noRuleApplies && !titleRules.isEmpty && titleUnavailable
                    ? .undecided
                    : combined
            switch outcome {
            case .matched(let id):
                Log.debug("PROCESS RULE HIT: \(id) across \(candidates.count) candidate(s)")
            case .noRuleApplies:
                Log.debug("PROCESS RULE MISS: \(candidates.count) candidate(s) agree no rule applies")
            case .undecided:
                Log.debug("PROCESS RULE UNDECIDED: \(candidates.count) candidate(s) disagree or title unavailable → \(perSurface)")
            case .awaitingPane:
                Log.debug("HERDR PROCESS INFO UNAVAILABLE")
            }
            return outcome
        }

        return !titleRules.isEmpty && titleUnavailable ? .undecided : .noRuleApplies
    }

    /// True when the host terminal's focused surface is the herdr client.
    /// Requires either a unique host-tty candidate listing `herdr`, or a host
    /// window title of `herdr` (Ghostty/iTerm typically keep it there). The
    /// title fallback covers cases where cwd heuristics stay ambiguous.
    private func hostLooksLikeHerdr(_ candidates: [[String]], title: String?) -> Bool {
        let hasHerdr: ([String]) -> Bool = { procs in
            procs.contains { $0.caseInsensitiveCompare("herdr") == .orderedSame }
        }
        if candidates.count == 1, hasHerdr(candidates[0]) { return true }
        // Mention, not equality: a herdr tab's title may be `herdr`, the whole
        // command line (`herdr session attach work`), or a pane title herdr
        // appended itself to (`π - herdr`).
        if let title, title.mentionsAny(of: ["herdr"]) {
            // Title says herdr; still require that we didn't confidently resolve
            // a *different* single tty (e.g. nvim) — that would mean the title
            // is stale or user-set and the process tree is more trustworthy.
            if candidates.count == 1 { return hasHerdr(candidates[0]) }
            return true
        }
        return false
    }

    private func updateHerdrPolling(bid: String, tty: dev_t?, pane: HerdrClient.FocusedPane?) {
        lastHerdrFingerprint = pane?.fingerprint
        herdrPollBid = bid
        herdrPollTty = tty
        guard herdrPoll == nil else { return }
        // 250ms is snappy enough for tab switches without hammering the socket
        // (each tick is two short AF_UNIX RPCs, ~sub-ms when local).
        herdrPoll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.herdrPollTick()
        }
    }

    private func stopHerdrPolling() {
        herdrPoll?.invalidate()
        herdrPoll = nil
        herdrPollBid = nil
        herdrPollTty = nil
        lastHerdrFingerprint = nil
    }

    private func herdrPollTick() {
        guard enabled, let bid = herdrPollBid, isFrontmost(bid), isTerminalWithRules(bid) else {
            stopHerdrPolling()
            return
        }
        // AX and activation events recheck the host. Between those events, use
        // the confirmed tty to find the pane without another native tab lookup.
        // A single RPC failure is treated as transient — stopping the timer
        // here would miss later herdr tab switches until some unrelated AX event.
        let tabCwd = getFocusedTabInfo(bid: bid)?.cwd
        guard let pane = HerdrClient.focusedPane(tabCwd: tabCwd, tabTty: herdrPollTty) else { return }
        let fp = pane.fingerprint
        guard fp != lastHerdrFingerprint else { return }
        Log.debug("HERDR FOCUS CHANGE: \(lastHerdrFingerprint ?? "nil") → \(fp)")
        if let id = resolveInputSource(for: bid), isFrontmost(bid) { selectInputSource(id) }
    }

    // MARK: AX Helpers

    private func getFocusedWindow(bid: String) -> AXUIElement? {
        guard let el = elements[bid] else { return nil }
        var win: AnyObject?
        guard AXUIElementCopyAttributeValue(el, kAXFocusedWindowAttribute as CFString, &win) == .success,
              let raw = win,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private func getFocusedWindowTitle(bid: String) -> String? {
        if let signalOverride { return signalOverride.title }
        guard let app = elements[bid] else { return nil }
        return TerminalAdapters.adapter(for: bid).focusedTitle(appElement: app)
    }

    /// `cwd` is resolved for comparing against process working directories;
    /// `reported` keeps the terminal's own spelling, which is what its window
    /// title would show.
    private struct TabInfo { let cwd: String; let reported: String; let tty: dev_t? }

    private func getFocusedTabInfo(bid: String) -> TabInfo? {
        if let signalOverride {
            guard let cwd = signalOverride.cwd else { return nil }
            return TabInfo(cwd: CanonicalPath.of(cwd), reported: cwd, tty: nil)
        }
        guard let win = getFocusedWindow(bid: bid) else { return nil }
        var val: AnyObject?
        guard AXUIElementCopyAttributeValue(win, kAXDocumentAttribute as CFString, &val) == .success,
              let urlStr = val as? String,
              let url = URL(string: urlStr) else { return nil }
        Log.debug("AXDocument raw=\(urlStr)")
        let path = url.path
        guard !path.isEmpty else { return nil }
        let tty = URLComponents(string: urlStr)?.queryItems?
            .first(where: { $0.name == "tty" })?.value
            .flatMap { Self.ttyDev(forName: $0) }
        return TabInfo(cwd: CanonicalPath.of(path), reported: path, tty: tty)
    }

    /// Look up `/dev/<name>`'s rdev so we can compare against `kinfo_proc.e_tdev`.
    /// Exposed (internal) because terminal adapters resolve their own tty names
    /// (AppleScript, CLI output) and need to convert to dev_t for filtering.
    static func ttyDev(forName name: String) -> dev_t? {
        var st = stat()
        guard lstat("/dev/" + name, &st) == 0 else { return nil }
        return st.st_rdev
    }

    // MARK: Process Helpers

    private func processCWD(_ pid: Int32) -> String? {
        var pathInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &pathInfo, size)
        guard ret == size else { return nil }
        let raw = withUnsafePointer(to: pathInfo.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        return CanonicalPath.of(raw)
    }

    private func procName(from kp: kinfo_proc) -> String {
        withUnsafePointer(to: kp.kp_proc.p_comm) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                String(cString: $0)
            }
        }
    }

    /// Best-effort "real" process name for rule matching. Naming rules live in
    /// `ProcessNaming` (pure, unit-tested); this wrapper owns the one piece of
    /// I/O they need — reading argv, and only when there is something to gain.
    private func resolvedProcName(pid: Int32, comm: String) -> String {
        guard ProcessNaming.needsArgv(comm: comm) else { return comm }
        return ProcessNaming.resolve(comm: comm, argv: processArgv(pid))
    }


    /// Read a process's argument vector via `KERN_PROCARGS2`. Returns nil when
    /// the process is gone or owned by another user (foreign argv is
    /// restricted). Buffer layout: `int argc` · exec_path · NUL padding · argc
    /// NUL-terminated argv strings · environment.
    private func processArgv(_ pid: Int32) -> [String]? {
        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        var argmaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&argmaxMib, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else { return nil }

        var buf = [UInt8](repeating: 0, count: Int(argmax))
        var size = Int(argmax)
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return nil }

        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return nil }

        var cursor = MemoryLayout<Int32>.size
        // Skip the exec_path string and the NUL padding before argv[0].
        while cursor < size && buf[cursor] != 0 { cursor += 1 }
        while cursor < size && buf[cursor] == 0 { cursor += 1 }

        var argv: [String] = []
        var parsed: Int32 = 0
        while parsed < argc && cursor < size {
            let start = cursor
            while cursor < size && buf[cursor] != 0 { cursor += 1 }
            if cursor > start, let s = String(bytes: buf[start..<cursor], encoding: .utf8) {
                argv.append(s)
            }
            cursor += 1   // step over the NUL terminator
            parsed += 1
        }
        return argv.isEmpty ? nil : argv
    }

    private func getTerminalCandidates(bid: String, title: String?, tabInfo: TabInfo?)
        -> (processes: [[String]], tty: dev_t?) {
        // When the user runs multiple instances of the same terminal app
        // (e.g. several kitty windows, each a separate process), prefer the
        // currently active one — that's the instance whose focus event
        // brought us here. Falls back to first match for safety.
        let apps = NSWorkspace.shared.runningApplications
        guard let app = apps.first(where: { $0.bundleIdentifier == bid && $0.isActive })
                ?? apps.first(where: { $0.bundleIdentifier == bid }) else { return ([], nil) }
        let termPid = app.processIdentifier
        let nativeTty = signalOverride == nil ? TerminalAdapters.adapter(for: bid).focusedTty(appPid: termPid) : nil

        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return ([], nil) }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { return ([], nil) }
        let actual = size / MemoryLayout<kinfo_proc>.stride

        struct PE { let pid: Int32; let ppid: Int32; let tdev: dev_t; let isFg: Bool; let comm: String }
        var entries: [PE] = []
        entries.reserveCapacity(actual)
        for i in 0..<actual {
            let kp = procs[i]
            entries.append(PE(
                pid: kp.kp_proc.p_pid,
                ppid: kp.kp_eproc.e_ppid,
                tdev: kp.kp_eproc.e_tdev,
                isFg: kp.kp_eproc.e_pgid == kp.kp_eproc.e_tpgid,
                comm: procName(from: kp)
            ))
        }

        // Real names for the candidate lists handed to the rule matcher.
        // Cached per call — resolvedProcName may read argv (a sysctl) for
        // runtime-wrapped or truncated names, so we resolve each pid at most
        // once. Shell heuristics below keep using raw `comm` intentionally.
        var nameCache: [Int32: String] = [:]
        func resolved(_ pe: PE) -> String {
            if let cached = nameCache[pe.pid] { return cached }
            let name = self.resolvedProcName(pid: pe.pid, comm: pe.comm)
            nameCache[pe.pid] = name
            return name
        }

        var descendants = Set<Int32>()
        var queue: [Int32] = [termPid]
        while let p = queue.popLast() {
            for e in entries where e.ppid == p {
                descendants.insert(e.pid)
                queue.append(e.pid)
            }
        }

        // 1. Exact tty from OSC 7 or a terminal's native API.
        if let tty = nativeTty ?? tabInfo?.tty {
            // All processes on this tty, not just the foreground process group.
            // Foreground flips when cc/claude spawns tool subprocesses (bash,
            // grep, ...) — but `claude` is still alive on the tty, so a full
            // listing keeps the claude rule matching during "thinking" pauses.
            let procs = entries.filter { descendants.contains($0.pid) && $0.tdev == tty }.map(resolved)
            Log.debug("TTY DIRECT: tty=\(tty) source=\(nativeTty != nil ? "native" : "osc7") procs=\(procs)")
            return (procs.isEmpty ? [] : [procs], tty)
        }

        // 2. No cwd from AXDocument either (Alacritty and similar minimal
        //    terminals). Return foreground processes of every tty under the
        //    app's process tree. If multiple ttys exist (e.g. several
        //    Alacritty windows sharing one process), try to narrow to the
        //    focused one by matching the AXTitle against fg process names —
        //    Alacritty's title tracks the focused window's running command.
        guard let tabCWD = tabInfo?.cwd else {
            var byTty: [dev_t: [String]] = [:]
            var shellPidPerTty: [dev_t: Int32] = [:]
            let shellNamesFallback: Set<String> = ["zsh", "bash", "fish", "login"]
            for e in entries where descendants.contains(e.pid) && e.tdev != 0 {
                if e.isFg {
                    byTty[e.tdev, default: []].append(resolved(e))
                }
                if shellNamesFallback.contains(e.comm) {
                    shellPidPerTty[e.tdev] = e.pid
                }
            }
            let rawTitle = title ?? ""
            if byTty.count > 1 {
                // 1. Title literally names a fg process (e.g. "cc-connect",
                //    "✳ Claude Code"). Catches Warp's cc/cc-connect tabs.
                //    Shell process names are excluded so a title like
                //    "Running zsh in foo" doesn't match every candidate.
                for (_, procs) in byTty {
                    let nonShellOnly = procs.filter { !shellNamesFallback.contains($0) }
                    if rawTitle.mentionsAny(of: nonShellOnly) {
                        Log.debug("DESCENDANT FALLBACK: title=\(rawTitle) proc-match → \(procs)")
                        return ([procs], nil)
                    }
                }

                // 2. Title is a bare path (Warp tags idle shell tabs with
                //    their cwd). Match against each candidate shell's cwd
                //    to pick the focused one. When multiple ttys share the
                //    cwd, prefer the one whose fg is only a shell — a
                //    bare-cwd title means the user is at a prompt, not
                //    running a foreground command. Gate on `~`/`/` prefix
                //    so titles like "bwg-us:~" (ssh tab) don't false-match.
                if rawTitle.hasPrefix("~") || rawTitle.hasPrefix("/") {
                    let expanded = CanonicalPath.of((rawTitle as NSString).expandingTildeInPath)
                    var matches: [(dev_t, [String])] = []
                    for (tdev, procs) in byTty {
                        guard let pid = shellPidPerTty[tdev],
                              let cwd = processCWD(pid) else { continue }
                        if cwd == expanded { matches.append((tdev, procs)) }
                    }
                    if let shellOnly = matches.first(where: { (_, procs) in
                        procs.allSatisfy { shellNamesFallback.contains($0) }
                    }) {
                        Log.debug("DESCENDANT FALLBACK: title=\(rawTitle) cwd+shell-only → \(shellOnly.1)")
                        return ([shellOnly.1], nil)
                    }
                    if let first = matches.first {
                        Log.debug("DESCENDANT FALLBACK: title=\(rawTitle) cwd-match \(expanded) → \(first.1)")
                        return ([first.1], nil)
                    }
                }
            }
            let result = Array(byTty.values)
            Log.debug("DESCENDANT FALLBACK: \(result.count) ttys title=\(rawTitle) (no narrowing)")
            return (result, nil)
        }

        let shellNames: Set<String> = ["zsh", "bash", "fish", "login"]
        let shells = entries.filter { descendants.contains($0.pid) && $0.tdev != 0 && shellNames.contains($0.comm) }

        var candidateTdevs: [dev_t] = []
        var matched = Set<dev_t>()
        for shell in shells {
            guard !matched.contains(shell.tdev) else { continue }
            if processCWD(shell.pid) == tabCWD {
                matched.insert(shell.tdev)
                candidateTdevs.append(shell.tdev)
            }
        }

        guard !candidateTdevs.isEmpty else { return ([], nil) }

        // Per-tty foreground process list — used by the heuristics below
        // (e.g. "is this tty currently idle at a shell prompt?").
        let fgByTty: [dev_t: [String]] = {
            var m: [dev_t: [String]] = [:]
            for e in entries where descendants.contains(e.pid) && e.isFg && e.tdev != 0 {
                m[e.tdev, default: []].append(e.comm)
            }
            return m
        }()

        // Full process list per tty — used for what we hand to the rule
        // matcher. Including non-fg processes keeps `claude` discoverable
        // while cc spawns transient tool subprocesses that briefly own
        // the foreground process group.
        func ttyProcs(_ td: dev_t) -> [String] {
            entries.filter { descendants.contains($0.pid) && $0.tdev == td }.map(resolved)
        }

        // Several tabs share this cwd. The window title is the only per-tab
        // signal Ghostty gives us, so it decides which one has focus.
        let surfaces = candidateTdevs.map { td in
            SurfaceNarrowing.Surface(id: String(td),
                                     foreground: fgByTty[td] ?? [],
                                     all: ttyProcs(td))
        }
        let narrowed = SurfaceNarrowing.narrow(surfaces,
                                               title: title ?? "",
                                               cwd: tabInfo?.reported ?? tabCWD)
        if narrowed.count < surfaces.count {
            Log.debug("CWD NARROWED: \(surfaces.count) → \(narrowed.map(\.id))")
        }
        return (narrowed.map(\.all), nil)
    }

    // MARK: Event Handlers

    @objc private func activated(_ n: Notification) {
        guard enabled, let app = runningApp(from: n), let bid = app.bundleIdentifier else { return }
        if needsObserver(bid) { attach(bid, pid: app.processIdentifier) }
        if isTerminalWithRules(bid) {
            debouncedResolve(bid)
        } else {
            if let id = resolveInputSource(for: bid) {
                selectInputSource(id)
            }
        }
    }

    private func handleWindowFocus(_ bid: String) {
        guard enabled else { return }
        // AX window / focused-element / title notifications also fire while an
        // app is in the *background* — most painfully for a terminal whose
        // foreground program animates its title (e.g. Claude Code's braille
        // spinner). Without this guard those background ticks would let the
        // terminal's rule reach across and switch the input method of whatever
        // app is actually in front (Obsidian, a browser, …). Only act when the
        // event's app is the one the user is currently looking at.
        guard isFrontmost(bid) else { return }
        if isTerminalWithRules(bid) {
            debouncedResolve(bid)
        } else {
            if let id = resolveInputSource(for: bid) {
                selectInputSource(id)
            }
        }
    }

    private func debouncedResolve(_ bid: String) {
        termDebounce?.invalidate()
        termDebounce = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self, self.enabled else { return }
            // Re-check at fire time: during the debounce the user may have
            // switched away from the terminal (e.g. to Obsidian), and we must
            // not yank the now-frontmost app's input method.
            guard self.isFrontmost(bid) else { return }
            if let id = self.resolveInputSource(for: bid), self.isFrontmost(bid) {
                selectInputSource(id)
            }
        }
    }

    private func isFrontmost(_ bid: String) -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bid
    }

    @objc private func launched(_ n: Notification) {
        guard let bid = runningApp(from: n)?.bundleIdentifier, needsObserver(bid) else { return }
        attach(bid)
    }

    @objc private func terminated(_ n: Notification) {
        guard let app = runningApp(from: n), let bid = app.bundleIdentifier,
              contexts[bid]?.pid == app.processIdentifier else { return }
        detach(bid)
    }

    private func runningApp(from n: Notification) -> NSRunningApplication? {
        n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    }

    private func needsObserver(_ bid: String) -> Bool {
        isTerminalWithRules(bid) || RuleStore.shared.rules.contains { $0.enabled && $0.appBundleID == bid }
    }

    func attach(_ bid: String) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
        guard let app = apps.first(where: \.isActive) ?? apps.first else { return }
        attach(bid, pid: app.processIdentifier)
    }

    private func attach(_ bid: String, pid: pid_t) {
        if contexts[bid]?.pid == pid, observers[bid] != nil { return }
        detach(bid)

        let el  = AXUIElementCreateApplication(pid)
        elements[bid] = el

        let ctx = AXContext(bid, pid: pid, monitor: self)
        contexts[bid] = ctx
        let ptr = UnsafeMutableRawPointer(Unmanaged.passUnretained(ctx).toOpaque())

        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let c = Unmanaged<AXContext>.fromOpaque(refcon).takeUnretainedValue()
            guard let m = c.monitor, m.enabled else { return }
            m.handleWindowFocus(c.bundleID)
        }

        var obs: AXObserver?
        guard AXObserverCreate(pid, cb, &obs) == .success, let observer = obs else { return }
        observers[bid] = observer

        var notifs = [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] as [CFString]
        if terminalBundleIDs.contains(bid) {
            notifs.append(kAXFocusedUIElementChangedNotification as CFString)
            if TerminalAdapters.adapter(for: bid).needsTitleChangeNotification {
                notifs.append(kAXTitleChangedNotification as CFString)
            }
        }
        for name in notifs { AXObserverAddNotification(observer, el, name, ptr) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func detach(_ bid: String) {
        if let obs = observers[bid], let el = elements[bid] {
            let notifs = [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                          kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification] as [CFString]
            for n in notifs { AXObserverRemoveNotification(obs, el, n) }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        observers.removeValue(forKey: bid)
        elements.removeValue(forKey: bid)
        contexts.removeValue(forKey: bid)
    }

    // MARK: Diagnostics

    /// Every signal the terminal matcher consumes, as plain JSON-ready values.
    /// Used by `TermIMS diagnose` so the resolution path can be inspected from
    /// a shell rather than inferred from the debug log.
    func diagnosticSnapshot(bid: String) -> [String: Any] {
        var out: [String: Any] = ["bundleID": bid,
                                  "isTerminal": terminalBundleIDs.contains(bid)]

        let hostTitle = getFocusedWindowTitle(bid: bid)
        out["hostTitle"] = hostTitle ?? NSNull()

        let tabInfo = getFocusedTabInfo(bid: bid)
        out["cwd"] = tabInfo?.cwd ?? NSNull()
        out["osc7Tty"] = tabInfo?.tty.map { String($0) } ?? NSNull()

        let host = getTerminalCandidates(bid: bid, title: hostTitle, tabInfo: tabInfo)
        out["hostCandidates"] = host.processes
        out["focusedTty"] = host.tty.map { String($0) } ?? NSNull()

        let looksHerdr = hostLooksLikeHerdr(host.processes, title: hostTitle)
        out["hostLooksLikeHerdr"] = looksHerdr
        if looksHerdr, let pane = HerdrClient.focusedPane(tabCwd: tabInfo?.cwd, tabTty: host.tty) {
            out["herdrPane"] = ["title": (pane.title as Any?) ?? NSNull(),
                                "candidates": pane.candidates,
                                "processesAvailable": pane.processesAvailable,
                                "fingerprint": pane.fingerprint]
        } else {
            out["herdrPane"] = NSNull()
        }

        let store = RuleStore.shared
        out["rules"] = store.terminalRules.filter(\.enabled).map {
            ["type": $0.matchType.rawValue, "pattern": $0.pattern, "im": $0.inputSourceName]
        }
        // Two resolutions: the first sees no prior app, so it is the
        // "arriving from elsewhere" answer; the second sees the same app and
        // is the "already inside, switching tabs" one — where an undecided
        // surface holds instead of switching.
        let onEntry = resolveInputSource(for: bid)
        let within = resolveInputSource(for: bid)
        out["resolved"] = (onEntry as Any?) ?? NSNull()
        out["resolvedOnEntry"] = (onEntry as Any?) ?? NSNull()
        out["resolvedWithin"] = (within as Any?) ?? NSNull()
        out["holdsWithinApp"] = (within == nil && onEntry != nil)
        return out
    }

}

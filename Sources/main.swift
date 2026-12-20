// Claude Island — a Dynamic Island for the Mac notch that shows your Claude Code sessions live.
//
// Two data sources, merged:
//   1. Polling (out of the box): ~/.claude/sessions/<pid>.json is a live registry of running
//      sessions (status busy/idle, name, cwd), and ~/.claude/projects/**/<id>.jsonl transcripts
//      tell us what each one is doing right now.
//   2. Hooks (optional, exact): Claude Code hooks POST their JSON to http://127.0.0.1:47823/event,
//      which gives instant "needs your permission", "finished", "running Bash" events.

import AppKit
import Network
import Security
import SwiftUI

// MARK: - Model

enum SessionState: Int, Comparable {
    case attention = 0, working, done, idle
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .attention: return "Needs you"
        case .working: return "Working"
        case .done: return "Done"
        case .idle: return "Idle"
        }
    }

    var color: Color {
        switch self {
        case .attention: return Color(red: 1.00, green: 0.80, blue: 0.22)
        case .working: return Color(red: 0.89, green: 0.50, blue: 0.36)
        case .done: return Color(red: 0.24, green: 0.84, blue: 0.45)
        case .idle: return Color(white: 0.55)
        }
    }
}

struct ClaudeSession: Identifiable, Equatable {
    let id: String
    var name: String
    var cwd: String
    var branch: String?
    var state: SessionState
    var activity: String
    var since: Date
    var entrypoint: String?
    var lastPrompt: String?
    /// Set for threads in a claude.ai Project (they run in the cloud, not on this Mac).
    var projectName: String? = nil
    var project: String { projectName ?? (cwd.isEmpty ? "—" : (cwd as NSString).lastPathComponent) }
    var isProjectThread: Bool { projectName != nil }
}

struct HookState {
    var state: SessionState = .idle
    var activity: String = ""
    var at = Date()
    var cwd: String?
    var transcriptPath: String?
    var prompt: String?
    var ended = false
}

struct TranscriptInfo {
    var mtime: Date
    var size: UInt64
    var workingActivity: String? = nil // what it is doing right now (based on last entry)
    var pendingTool: String? = nil // tool_use with no result yet
    var lastText: String? = nil // last thing Claude said
    var lastPrompt: String? = nil
    var aiTitle: String? = nil
    var branch: String? = nil
}

// MARK: - Store

final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [ClaudeSession] = []
    @Published private(set) var peek: String?
    @Published private(set) var hooksLive = false
    @Published var toast: String?

    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var hooks: [String: HookState] = [:]
    private var transcripts: [String: TranscriptInfo] = [:]
    private var pathCache: [String: URL] = [:]
    private var previous: [String: SessionState] = [:]
    private var timer: Timer?
    private var demo = false
    private var projectThreads: [ClaudeSession] = []

    var activeCount: Int { sessions.filter { $0.state != .idle }.count }
    var top: ClaudeSession? { sessions.first }

    func start(demo: Bool = false) {
        self.demo = demo
        if demo { loadDemo(); return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
    }

    // MARK: Refresh (polling)

    func refresh() {
        guard !demo else { return }
        let now = Date()
        var out: [String: ClaudeSession] = [:]

        // 1. Live registry of running sessions.
        let regDir = home.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: regDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sid = j["sessionId"] as? String,
                  let pid = (j["pid"] as? NSNumber)?.int32Value,
                  isAlive(pid) else { continue }

            let cwd = j["cwd"] as? String ?? ""
            let raw = (j["status"] as? String ?? "idle").lowercased()
            let statusAt = msDate(j["statusUpdatedAt"]) ?? msDate(j["updatedAt"]) ?? now
            let t = transcript(sid: sid, cwd: cwd, hint: hooks[sid]?.transcriptPath)

            var state: SessionState
            var activity: String
            switch raw {
            case "busy", "running", "working":
                state = .working
                activity = t?.workingActivity ?? "Thinking…"
            case "idle", "ready", "done":
                state = .done
                activity = t?.lastText ?? "Ready"
            default: // waiting / blocked / permission / anything we don't know: assume it wants you
                state = .attention
                activity = t?.pendingTool.map { "Wants to use \($0)" } ?? raw.capitalized
            }
            if state == .working, let tool = t?.pendingTool, let ask = askingTool(tool) {
                state = .attention; activity = ask
            }

            var s = ClaudeSession(
                id: sid,
                name: (j["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? t?.aiTitle ?? (cwd as NSString).lastPathComponent,
                cwd: cwd, branch: t?.branch, state: state, activity: activity, since: statusAt,
                entrypoint: j["entrypoint"] as? String, lastPrompt: t?.lastPrompt
            )
            if let h = hooks[sid] { merge(&s, hook: h, registryAt: statusAt) }
            if s.state == .done, now.timeIntervalSince(s.since) > 15 * 60 { s.state = .idle }
            out[sid] = s
        }

        // 2. Sessions we only know about through hooks (e.g. older CLI versions without a registry).
        for (sid, h) in hooks where out[sid] == nil && !h.ended {
            let age = now.timeIntervalSince(h.at)
            if age > (h.state == .working || h.state == .attention ? 2 * 3600 : 20 * 60) { continue }
            let cwd = h.cwd ?? ""
            let t = transcript(sid: sid, cwd: cwd, hint: h.transcriptPath)
            var s = ClaudeSession(
                id: sid, name: t?.aiTitle ?? (cwd as NSString).lastPathComponent, cwd: cwd, branch: t?.branch,
                state: h.state, activity: h.activity, since: h.at, entrypoint: nil,
                lastPrompt: h.prompt ?? t?.lastPrompt
            )
            if s.state == .done, age > 15 * 60 { s.state = .idle }
            out[sid] = s
        }

        // 3. Threads in claude.ai Projects (fetched by ProjectThreadsFetcher).
        for var t in projectThreads where out[t.id] == nil {
            if t.state == .done, now.timeIntervalSince(t.since) > 15 * 60 { t.state = .idle }
            out[t.id] = t
        }

        let sorted = out.values.sorted { a, b in a.state != b.state ? a.state < b.state : a.since > b.since }

        previous = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0.state) })
        if sorted != sessions { sessions = sorted }
    }

    func setProjectThreads(_ threads: [ClaudeSession]) {
        guard !demo, threads != projectThreads else { return }
        projectThreads = threads
        refresh()
    }

    private func merge(_ s: inout ClaudeSession, hook h: HookState, registryAt: Date) {
        // Latest information wins, but a hook saying "needs you" is not undone by the registry
        // still reporting busy (permission prompts happen in the middle of a busy turn).
        let hookIsNewer = h.at >= registryAt.addingTimeInterval(-0.5)
        let stickyAttention = h.state == .attention && s.state == .working
        guard hookIsNewer || stickyAttention else { return }
        s.state = h.state
        if !h.activity.isEmpty { s.activity = h.activity }
        s.since = max(h.at, s.since)
        if let p = h.prompt { s.lastPrompt = p }
    }

    private func showPeek(_ id: String) {
        peek = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.peek == id { self?.peek = nil }
        }
    }

    func clearPeek() { peek = nil }

    // MARK: Hooks

    func handleHook(_ j: [String: Any]) {
        guard let sid = j["session_id"] as? String, let ev = j["hook_event_name"] as? String else { return }
        hooksLive = true
        var h = hooks[sid] ?? HookState()
        if let c = j["cwd"] as? String { h.cwd = c }
        if let p = j["transcript_path"] as? String { h.transcriptPath = p }

        switch ev {
        case "SessionStart":
            h.state = .done; h.activity = "Ready"; h.ended = false
        case "UserPromptSubmit":
            h.state = .working; h.activity = "Thinking…"
            h.prompt = (j["prompt"] as? String).map(oneLine)
        case "PreToolUse":
            let tool = j["tool_name"] as? String ?? "tool"
            if let ask = askingTool(tool) {
                h.state = .attention; h.activity = ask
            } else {
                h.state = .working; h.activity = describeTool(tool, j["tool_input"] as? [String: Any])
            }
        case "PostToolUse", "PostToolUseFailure":
            h.state = .working; h.activity = "Thinking…"
        case "Notification":
            let msg = j["message"] as? String ?? "Claude needs your attention"
            let type = (j["notification_type"] as? String ?? "").lowercased()
            let isIdleNag = type.contains("idle") || msg.lowercased().contains("waiting for your input")
            if isIdleNag {
                if h.state != .done { h.state = .done; h.activity = "Waiting for your input" }
            } else {
                h.state = .attention; h.activity = msg
            }
        case "Stop":
            h.state = .done
            let t = h.transcriptPath.map { parseTranscript(URL(fileURLWithPath: $0)) }
            h.activity = t?.lastText ?? "Finished"
        case "SessionEnd":
            h.ended = true; h.state = .idle
        default:
            return
        }
        h.at = Date()
        hooks[sid] = h
        refresh()
    }

    // MARK: Transcripts

    private func transcript(sid: String, cwd: String, hint: String?) -> TranscriptInfo? {
        guard let url = transcriptURL(sid: sid, cwd: cwd, hint: hint) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let mtime = attrs[.modificationDate] as? Date ?? .distantPast
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if let c = transcripts[sid], c.mtime == mtime, c.size == size { return c }
        var info = parseTranscript(url)
        info.mtime = mtime; info.size = size
        // ai-title is written rarely; keep an old one if it scrolled out of the tail window.
        if info.aiTitle == nil { info.aiTitle = transcripts[sid]?.aiTitle }
        transcripts[sid] = info
        return info
    }

    private func transcriptURL(sid: String, cwd: String, hint: String?) -> URL? {
        if let u = pathCache[sid] { return u }
        let fm = FileManager.default
        if let hint, fm.fileExists(atPath: hint) { pathCache[sid] = URL(fileURLWithPath: hint); return pathCache[sid] }
        let projects = home.appendingPathComponent(".claude/projects")
        let encoded = String(cwd.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        let guess = projects.appendingPathComponent(encoded).appendingPathComponent("\(sid).jsonl")
        if fm.fileExists(atPath: guess.path) { pathCache[sid] = guess; return guess }
        for dir in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            let u = dir.appendingPathComponent("\(sid).jsonl")
            if fm.fileExists(atPath: u.path) { pathCache[sid] = u; return u }
        }
        return nil
    }

    // MARK: Demo

    private func loadDemo() {
        let now = Date()
        sessions = [
            ClaudeSession(id: "a", name: "Dynamic Island for Mac", cwd: "/Users/me/code/claude-island", branch: "main",
                          state: .working, activity: "Bash · Build the app bundle", since: now.addingTimeInterval(-74),
                          entrypoint: "claude-desktop", lastPrompt: "can we make a dynamic island for mac"),
            ClaudeSession(id: "b", name: "Rotate API keys", cwd: "/Users/me/code/api-server", branch: "rotate-keys",
                          state: .attention, activity: "Claude needs your permission to use Bash", since: now.addingTimeInterval(-12),
                          entrypoint: nil, lastPrompt: nil),
            ClaudeSession(id: "c", name: "Flaky login test", cwd: "/Users/me/code/web-app", branch: nil,
                          state: .done, activity: "Fixed the race in the session check and added a regression test.", since: now.addingTimeInterval(-300),
                          entrypoint: nil, lastPrompt: nil),
            ClaudeSession(id: "d", name: "Merge open PRs", cwd: "", branch: nil,
                          state: .working, activity: "CI on PR 87, then merge · 3/6", since: now.addingTimeInterval(-540),
                          entrypoint: "project-thread", lastPrompt: "merge them", projectName: "signage"),
        ]
    }
}

// MARK: - Transcript parsing

func parseTranscript(_ url: URL) -> TranscriptInfo {
    var info = TranscriptInfo(mtime: .distantPast, size: 0)
    var conv: [String: Any]?
    for line in readTail(url).reversed() {
        if info.lastPrompt == nil, line.contains("\"type\":\"last-prompt\""),
           let j = parseJSON(line), let p = j["lastPrompt"] as? String {
            info.lastPrompt = oneLine(p)
        }
        if info.aiTitle == nil, line.contains("\"aiTitle\""), let j = parseJSON(line), let t = j["aiTitle"] as? String {
            info.aiTitle = t
        }
        let isConv = line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\"")
        guard isConv, conv == nil || info.lastText == nil, let j = parseJSON(line) else { continue }
        let type = j["type"] as? String
        guard type == "assistant" || type == "user", (j["isSidechain"] as? Bool) != true, (j["isMeta"] as? Bool) != true else { continue }

        if conv == nil {
            conv = j
            info.branch = (j["gitBranch"] as? String).flatMap { $0.isEmpty || $0 == "HEAD" ? nil : $0 }
        }
        if info.lastText == nil, type == "assistant",
           let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]],
           let text = content.last(where: { $0["type"] as? String == "text" })?["text"] as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            info.lastText = String(oneLine(text).prefix(160))
        }
        if conv != nil, info.lastText != nil, info.lastPrompt != nil { break }
    }

    if let j = conv {
        let content = (j["message"] as? [String: Any])?["content"]
        if j["type"] as? String == "assistant", let blocks = content as? [[String: Any]], let last = blocks.last {
            switch last["type"] as? String {
            case "tool_use":
                let name = last["name"] as? String ?? "tool"
                info.pendingTool = name
                info.workingActivity = describeTool(name, last["input"] as? [String: Any])
            case "thinking", "redacted_thinking":
                info.workingActivity = "Thinking…"
            default:
                info.workingActivity = "Writing…"
            }
        } else {
            info.workingActivity = "Thinking…"
        }
    }
    return info
}

func readTail(_ url: URL, maxBytes: UInt64 = 512 * 1024) -> [Substring] {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    let start = size > maxBytes ? size - maxBytes : 0
    try? fh.seek(toOffset: start)
    let data = (try? fh.readToEnd()) ?? Data()
    var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
    if start > 0, !lines.isEmpty { lines.removeFirst() } // partial line
    return Array(lines)
}

func parseJSON<S: StringProtocol>(_ s: S) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
}

func askingTool(_ tool: String) -> String? {
    switch tool {
    case "AskUserQuestion": return "Has a question for you"
    case "ExitPlanMode": return "Plan ready for your review"
    default: return nil
    }
}

func describeTool(_ tool: String, _ input: [String: Any]?) -> String {
    let file = (input?["file_path"] as? String ?? input?["notebook_path"] as? String).map { ($0 as NSString).lastPathComponent }
    switch tool {
    case "Bash":
        if let d = input?["description"] as? String, !d.isEmpty { return "Bash · \(d)" }
        if let c = input?["command"] as? String { return "$ " + String(oneLine(c).prefix(60)) }
        return "Running a command"
    case "Edit", "MultiEdit", "NotebookEdit": return "Editing \(file ?? "a file")"
    case "Write": return "Writing \(file ?? "a file")"
    case "Read": return "Reading \(file ?? "a file")"
    case "Grep", "Glob": return "Searching \((input?["pattern"] as? String).map { "“\($0.prefix(30))”" } ?? "the code")"
    case "WebSearch": return "Searching the web"
    case "WebFetch": return "Reading a web page"
    case "Agent", "Task": return "Agent · \(input?["description"] as? String ?? "working")"
    case "TodoWrite": return "Updating the plan"
    default:
        if tool.hasPrefix("mcp__") {
            let name = tool.split(separator: "_").last.map(String.init) ?? tool
            return name.replacingOccurrences(of: "-", with: " ").capitalized
        }
        return tool
    }
}

func oneLine(_ s: String) -> String {
    s.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
        .replacingOccurrences(of: "  ", with: " ")
        .trimmingCharacters(in: .whitespaces)
}

func msDate(_ v: Any?) -> Date? {
    (v as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
}

func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func shortDuration(_ t: TimeInterval) -> String {
    let s = Int(max(0, t))
    if s < 60 { return "\(s)s" }
    if s < 600 { return "\(s / 60)m \(s % 60)s" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h \(s % 3600 / 60)m"
}

// MARK: - Hook server (loopback HTTP)

final class HookServer {
    static let port: UInt16 = 47823
    private var listener: NWListener?
    var onEvent: (([String: Any]) -> Void)?

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { NSLog("ClaudeIsland: could not listen on \(Self.port)"); return }
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            self?.receive(c, Data())
        }
        l.stateUpdateHandler = { if case .failed(let e) = $0 { NSLog("ClaudeIsland: listener failed \(e)") } }
        l.start(queue: .main)
        listener = l
    }

    private func receive(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self).lowercased()
                let length = head.components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                let body = buf[r.upperBound...]
                if body.count >= length {
                    if let j = (try? JSONSerialization.jsonObject(with: Data(body.prefix(length)))) as? [String: Any] {
                        self?.onEvent?(j)
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    c.send(content: Data(resp.utf8), completion: .contentProcessed { _ in c.cancel() })
                    return
                }
            }
            if complete || error != nil || buf.count > 8 << 20 { c.cancel(); return }
            self?.receive(c, buf)
        }
    }
}

// MARK: - Usage (from local transcripts)

struct ModelShare: Equatable, Identifiable {
    var id: String { name }
    let name: String
    let tokens: Int
}

struct UsageSummary: Equatable {
    var windowStart: Date?
    var windowTokens = 0
    var today = 0
    var week = 0
    var todayReplies = 0
    var days: [Int] = Array(repeating: 0, count: 7) // oldest … today
    var dayLabels: [String] = Array(repeating: "", count: 7)
    var models: [ModelShare] = []
    var loaded = false
    var busiestDay: Int { max(days.max() ?? 0, 1) }
}

/// Reads token usage from every transcript changed in the last 8 days. Files are read incrementally:
/// only bytes appended since the last scan are parsed. Counts input + cache writes + output tokens
/// (cache reads are left out: they are cheap and would drown everything else).
final class UsageScanner: ObservableObject {
    @Published private(set) var summary = UsageSummary()

    private final class FileState {
        var offset: UInt64 = 0
        var samples: [(t: Date, tokens: Int, model: String)] = []
        var index: [String: Int] = [:] // message id -> sample index (streamed replies repeat the id)
    }

    private var files: [String: FileState] = [:]
    private let queue = DispatchQueue(label: "usage", qos: .utility)
    private var timer: Timer?
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func start() {
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.scan() }
    }

    func scan() {
        queue.async {
            let s = self.compute()
            DispatchQueue.main.async { if s != self.summary { self.summary = s } }
        }
    }

    func computeNow() { summary = compute() }

    func loadDemo() {
        var s = UsageSummary()
        s.windowStart = Date().addingTimeInterval(-2.3 * 3600)
        s.windowTokens = 1_840_000
        s.days = [420_000, 1_900_000, 760_000, 2_600_000, 310_000, 1_200_000, 2_100_000]
        s.today = s.days.last!
        s.week = s.days.reduce(0, +)
        s.todayReplies = 214
        s.dayLabels = ["S", "M", "T", "W", "T", "F", "S"]
        s.models = [ModelShare(name: "Opus 5.5", tokens: 7_100_000), ModelShare(name: "Sonnet 5.5", tokens: 1_700_000), ModelShare(name: "Haiku 5.5", tokens: 490_000)]
        s.loaded = true
        summary = s
    }

    private func compute() -> UsageSummary {
        let fm = FileManager.default
        let now = Date()
        let cutoff = now.addingTimeInterval(-8 * 86400)
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: keys) {
            for case let url as URL in e where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: Set(keys)),
                      let m = v.contentModificationDate, m >= cutoff else { continue }
                ingest(url, size: UInt64(v.fileSize ?? 0))
            }
        }

        var all: [(t: Date, tokens: Int, model: String)] = []
        for f in files.values { all.append(contentsOf: f.samples.filter { $0.t >= cutoff }) }
        all.sort { $0.t < $1.t }

        var s = UsageSummary()
        s.loaded = true
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let first = cal.date(byAdding: .day, value: -6, to: today)!
        for i in 0..<7 {
            let d = cal.date(byAdding: .day, value: i, to: first)!
            s.dayLabels[i] = cal.veryShortWeekdaySymbols[cal.component(.weekday, from: d) - 1]
        }
        var byModel: [String: Int] = [:]
        var blockStart: Date?
        for x in all {
            if x.t >= first {
                let i = cal.dateComponents([.day], from: first, to: cal.startOfDay(for: x.t)).day ?? 0
                if (0..<7).contains(i) { s.days[i] += x.tokens }
                s.week += x.tokens
                byModel[prettyModel(x.model), default: 0] += x.tokens
            }
            if x.t >= today { s.todayReplies += 1 }
            // 5-hour windows: start (floored to the hour) at the first message after the last window ran out.
            if blockStart == nil || x.t >= blockStart!.addingTimeInterval(5 * 3600) {
                blockStart = cal.dateInterval(of: .hour, for: x.t)?.start ?? x.t
            }
        }
        s.today = s.days[6]
        if let b = blockStart, now < b.addingTimeInterval(5 * 3600) {
            s.windowStart = b
            s.windowTokens = all.filter { $0.t >= b }.reduce(0) { $0 + $1.tokens }
        }
        s.models = byModel.map { ModelShare(name: $0.key, tokens: $0.value) }.sorted { $0.tokens > $1.tokens }
        return s
    }

    private func ingest(_ url: URL, size: UInt64) {
        let key = url.path
        let st = files[key] ?? FileState()
        files[key] = st
        if size < st.offset { st.offset = 0; st.samples = []; st.index = [:] } // rewritten
        guard size > st.offset, let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        let chunk = 8 << 20
        while st.offset < size {
            try? fh.seek(toOffset: st.offset)
            guard let data = try? fh.read(upToCount: chunk), !data.isEmpty else { break }
            guard let lastNL = data.lastIndex(of: UInt8(ascii: "\n")) else {
                if data.count < chunk { break } // incomplete last line: wait for the rest
                st.offset += UInt64(data.count) // a single line longer than a chunk: skip it
                continue
            }
            let complete = data[data.startIndex...lastNL]
            for line in complete.split(separator: UInt8(ascii: "\n")) { parseUsageLine(Data(line), into: st) }
            st.offset += UInt64(complete.count)
        }
    }

    private func parseUsageLine(_ line: Data, into st: FileState) {
        // Cheap pre-filter before JSON parsing.
        guard line.count > 40, line.range(of: Data("\"usage\"".utf8)) != nil,
              line.range(of: Data("\"type\":\"assistant\"".utf8)) != nil,
              let j = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              j["type"] as? String == "assistant",
              let msg = j["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any],
              let ts = j["timestamp"] as? String, let t = iso.date(from: ts) else { return }
        let model = msg["model"] as? String ?? "unknown"
        if model == "<synthetic>" { return }
        func n(_ k: String) -> Int { (usage[k] as? NSNumber)?.intValue ?? 0 }
        let tokens = n("input_tokens") + n("cache_creation_input_tokens") + n("output_tokens")
        let id = msg["id"] as? String ?? (j["uuid"] as? String ?? UUID().uuidString)
        if let i = st.index[id] {
            if tokens > st.samples[i].tokens { st.samples[i].tokens = tokens }
        } else {
            st.index[id] = st.samples.count
            st.samples.append((t, tokens, model))
        }
    }
}

func prettyModel(_ id: String) -> String {
    var parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
    if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() } // date suffix
    guard let family = parts.first else { return id }
    let version = parts.dropFirst().joined(separator: ".")
    return family.capitalized + (version.isEmpty ? "" : " " + version)
}

func modelColor(_ name: String) -> Color {
    let n = name.lowercased()
    if n.hasPrefix("opus") { return Color(red: 0.89, green: 0.50, blue: 0.36) }
    if n.hasPrefix("sonnet") { return Color(red: 0.47, green: 0.62, blue: 0.98) }
    if n.hasPrefix("haiku") { return Color(red: 0.36, green: 0.80, blue: 0.72) }
    if n.hasPrefix("fable") { return Color(red: 0.78, green: 0.56, blue: 0.95) }
    return Color(white: 0.6)
}

func formatTokens(_ n: Int) -> String {
    switch n {
    case ..<1000: return "\(n)"
    case ..<1_000_000: return String(format: n < 10_000 ? "%.1fK" : "%.0fK", Double(n) / 1000)
    default: return String(format: n < 10_000_000 ? "%.2fM" : "%.1fM", Double(n) / 1_000_000)
    }
}

// MARK: - Claude Code login (Keychain "Claude Code-credentials")

/// The Claude Code account login, as `claude` → /login stores it. The access token lasts a few hours;
/// when it has run out we renew it the way Claude Code does (refresh-token grant against
/// platform.claude.com) and write the new tokens back into the same Keychain entry, so `claude`
/// keeps working with them. Tokens are never logged or written anywhere else.
enum ClaudeLogin {
    struct Creds { let token: String; let plan: String?; let tier: String?; let org: String? }

    private static let service = "Claude Code-credentials"
    private static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e" // Claude Code's public OAuth client
    private static let lock = NSLock()

    /// A usable login, renewed first if it has expired (or is about to). nil = not signed in.
    static func current() -> Creds? {
        lock.lock(); defer { lock.unlock() }
        guard let all = readAll(), let oauth = all["claudeAiOauth"] as? [String: Any] else { return nil }
        let expiresAt = (oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0
        if expiresAt > 0, expiresAt < (Date().timeIntervalSince1970 + 120) * 1000, let renewed = renewLocked(all) {
            return renewed
        }
        return creds(oauth)
    }

    /// Renews the login now. With force, even if it doesn't look expired (e.g. after a 401).
    @discardableResult
    static func renew(force: Bool = false) -> Creds? {
        lock.lock(); defer { lock.unlock() }
        guard let all = readAll() else { return nil }
        if !force, let oauth = all["claudeAiOauth"] as? [String: Any],
           ((oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0) > (Date().timeIntervalSince1970 + 120) * 1000 {
            return creds(oauth)
        }
        return renewLocked(all)
    }

    static func expiresAt() -> Date? {
        guard let oauth = readAll()?["claudeAiOauth"] as? [String: Any],
              let ms = (oauth["expiresAt"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    private static func creds(_ oauth: [String: Any]) -> Creds? {
        guard let t = oauth["accessToken"] as? String, !t.isEmpty else { return nil }
        return Creds(token: t, plan: oauth["subscriptionType"] as? String, tier: oauth["rateLimitTier"] as? String,
                     org: oauth["organizationUuid"] as? String)
    }

    private static func renewLocked(_ all: [String: Any]) -> Creds? {
        guard var oauth = all["claudeAiOauth"] as? [String: Any],
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty else { return nil }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientID,
        ])
        req.timeoutInterval = 20
        let (data, resp, _) = syncRequest(req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = j["access_token"] as? String else {
            NSLog("ClaudeIsland: login renewal failed (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))")
            return nil
        }
        oauth["accessToken"] = access
        if let r = j["refresh_token"] as? String { oauth["refreshToken"] = r }
        if let secs = (j["expires_in"] as? NSNumber)?.doubleValue {
            oauth["expiresAt"] = Int64((Date().timeIntervalSince1970 + secs) * 1000)
        }
        if let scope = j["scope"] as? String { oauth["scopes"] = scope.split(separator: " ").map(String.init) }
        var updated = all
        updated["claudeAiOauth"] = oauth
        guard write(updated) else {
            NSLog("ClaudeIsland: renewed the login but could not save it to the Keychain")
            return creds(oauth) // usable for now; `claude` will need /login if the old refresh token was rotated
        }
        return creds(oauth)
    }

    private static func readAll() -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func write(_ all: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: all) else { return false }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess
    }
}

func syncRequest(_ req: URLRequest) -> (Data?, URLResponse?, Error?) {
    var result: (Data?, URLResponse?, Error?) = (nil, nil, nil)
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { d, r, e in result = (d, r, e); done.signal() }.resume()
    done.wait()
    return result
}

// MARK: - Project threads (claude.ai Projects, run in the cloud)

/// Threads in your claude.ai Projects, read with the Claude Code login: the projects list
/// (/v1/code/channels, as `claude`'s /send-to-project uses it) and each project's threads, grouped by
/// status like the Threads panel in the Claude app. Resolved and archived threads are left out.
final class ProjectThreadsFetcher {
    private let queue = DispatchQueue(label: "claude-island.project-threads")
    private var timer: Timer?
    private var busy = false
    var onUpdate: (([ClaudeSession]) -> Void)?

    func start() {
        fetch()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.fetch() }
    }

    private func fetch() {
        guard !busy else { return }
        busy = true
        queue.async { [weak self] in
            let threads = Self.load()
            DispatchQueue.main.async {
                self?.busy = false
                if let threads { self?.onUpdate?(threads) } // nil = couldn't read; keep what we have
            }
        }
    }

    private static func get(_ path: String, token: String) -> (Int, Any?) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com" + path)!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("ccr-byoc-2025-07-29", forHTTPHeaderField: "anthropic-beta")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        let (data, resp, _) = syncRequest(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, data.flatMap { try? JSONSerialization.jsonObject(with: $0) })
    }

    static func load() -> [ClaudeSession]? {
        guard var token = ClaudeLogin.current()?.token else { return nil }
        var (code, body) = get("/v1/code/channels?scope=all", token: token)
        if code == 401, let renewed = ClaudeLogin.renew(force: true) {
            token = renewed.token
            (code, body) = get("/v1/code/channels?scope=all", token: token)
        }
        guard code == 200, let projects = (body as? [String: Any])?["data"] as? [[String: Any]] else { return nil }

        var out: [ClaudeSession] = []
        for p in projects where (p["archived_at"] as? String) == nil && (p["disabled_at"] as? String) == nil {
            guard let id = p["id"] as? String else { continue }
            let name = p["name"] as? String ?? "Project"
            let (c, b) = get("/v1/code/channels/\(id)/threads", token: token)
            guard c == 200, let sections = (b as? [String: Any])?["sections"] as? [[String: Any]] else { return nil }
            for section in sections {
                let status = section["status"] as? String ?? ""
                let state: SessionState
                switch status {
                case "needs_input", "failed": state = .attention
                case "working": state = .working
                case "idle": state = .done
                default: continue // resolved, archived
                }
                for t in section["data"] as? [[String: Any]] ?? [] {
                    if let s = thread(t, state: state, status: status, project: name) { out.append(s) }
                }
            }
        }
        return out
    }

    private static func thread(_ t: [String: Any], state: SessionState, status: String, project: String) -> ClaudeSession? {
        guard let id = t["id"] as? String else { return nil }
        let bound = (t["bound_sessions"] as? [[String: Any]])?.first
        let body = (t["body"] as? String).map(oneLine)
        let title = (bound?["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? body ?? "Thread"
        let step = bound?["current_step"] as? String
        let done = Int("\(bound?["steps_completed"] ?? "")"), total = Int("\(bound?["steps_total"] ?? "")")
        let progress = (done != nil && (total ?? 0) > 0) ? "\(done!)/\(total!)" : nil

        var activity: String
        switch status {
        case "failed": activity = "Failed" + (step.map { " · \($0)" } ?? "")
        case "needs_input": activity = step ?? "Waiting for your answer"
        case "working": activity = step ?? "Working…"
        default: activity = "Ready"
        }
        if status != "idle", let progress { activity += " · \(progress)" }

        let since = [t["last_reply_at"], t["created_at"]].compactMap { ($0 as? String).flatMap(parseISO) }.first ?? Date()
        return ClaudeSession(id: id, name: title, cwd: "", branch: nil, state: state, activity: activity, since: since,
                             entrypoint: "project-thread", lastPrompt: body, projectName: project)
    }
}

// MARK: - Plan limits (Anthropic usage endpoint, same data as /usage)

struct PlanLimit: Equatable, Identifiable {
    let id: String
    let label: String
    let percent: Double
    let resetsAt: Date?
}

enum PlanStatus: Equatable {
    case loading, needsLogin, expired, ok
    case failed(String)
}

/// Reads the Claude Code account login from the Keychain ("Claude Code-credentials", written by
/// `claude` → /login) and asks Anthropic for the plan's usage limits. The token stays in memory
/// for the length of one request; it is never stored or logged.
final class PlanFetcher: ObservableObject {
    @Published private(set) var status: PlanStatus = .loading
    @Published private(set) var limits: [PlanLimit] = []
    @Published private(set) var plan: String?
    @Published private(set) var updated: Date?

    private var timer: Timer?
    private var inFlight = false

    func start() {
        fetch()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.fetch() }
    }

    func fetchIfStale() {
        if let u = updated, Date().timeIntervalSince(u) < 60 { return }
        fetch()
    }

    func fetch() {
        guard !inFlight else { return }
        inFlight = true
        DispatchQueue.global(qos: .utility).async {
            let r = Self.load()
            DispatchQueue.main.async {
                self.inFlight = false
                self.status = r.status
                self.plan = r.plan
                if r.status == .ok { self.limits = r.limits; self.updated = Date() }
            }
        }
    }

    /// Blocking fetch, used by --snapshot.
    func fetchNow() {
        let r = Self.load()
        status = r.status; plan = r.plan
        if r.status == .ok { limits = r.limits; updated = Date() }
    }

    func loadDemo() {
        let now = Date()
        plan = "Ultra"
        limits = [
            PlanLimit(id: "seven_day", label: "Weekly · all models", percent: 65, resetsAt: now.addingTimeInterval(2.3 * 86400)),
            PlanLimit(id: "five_hour", label: "Current session", percent: 38, resetsAt: now.addingTimeInterval(3.2 * 3600)),
            PlanLimit(id: "weekly_scoped_fable", label: "Weekly · Fable", percent: 81, resetsAt: now.addingTimeInterval(2.3 * 86400)),
        ]
        status = .ok
        updated = now
    }

    private static func load() -> (status: PlanStatus, limits: [PlanLimit], plan: String?) {
        guard let creds = ClaudeLogin.current() else { return (.needsLogin, [], nil) }
        let plan = planName(creds.plan, tier: creds.tier)
        func request(_ token: String) -> (Data?, URLResponse?, Error?) {
            var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.timeoutInterval = 15
            return syncRequest(req)
        }
        var result = request(creds.token)
        if (result.1 as? HTTPURLResponse)?.statusCode == 401, let renewed = ClaudeLogin.renew(force: true) {
            result = request(renewed.token)
        }

        if let e = result.2 { return (.failed(e.localizedDescription), [], plan) }
        let code = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { return (.expired, [], plan) }
        guard code == 200, let data = result.0,
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (.failed("HTTP \(code)"), [], plan)
        }

        var limits = parseLimits(j)
        // Extra usage = paid credits that take over once plan limits run out. Not a limit, so it is
        // only shown while it is switched on.
        if let x = j["extra_usage"] as? [String: Any], x["is_enabled"] as? Bool == true,
           let u = (x["utilization"] as? NSNumber)?.doubleValue {
            let used = (x["used_credits"] as? NSNumber)?.doubleValue ?? 0
            let cap = (x["monthly_limit"] as? NSNumber)?.doubleValue ?? 0
            let dp = (x["decimal_places"] as? NSNumber)?.intValue ?? 2
            let scale = pow(10, Double(dp))
            limits.append(PlanLimit(id: "extra_usage",
                                    label: String(format: "Extra usage · $%.0f of $%.0f", used / scale, cap / scale),
                                    percent: u, resetsAt: nil))
        }
        return (.ok, limits, plan)
    }

}

/// Prefers the reply's `limits` list (named, includes per-model limits such as Fable); falls back to
/// the older top-level keys (five_hour, seven_day, …).
func parseLimits(_ j: [String: Any]) -> [PlanLimit] {
    if let list = j["limits"] as? [[String: Any]], !list.isEmpty {
        var out: [PlanLimit] = []
        for l in list {
            guard let pct = (l["percent_precise"] as? NSNumber ?? l["percent"] as? NSNumber)?.doubleValue else { continue }
            let kind = l["kind"] as? String ?? "limit"
            let group = l["group"] as? String ?? ""
            let model = ((l["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
            let scopeKey = l["scope_key"] as? String
            let label: String
            let name = (group + " " + kind).lowercased()
            let isSession = ["session", "five_hour", "5h", "hour"].contains { name.contains($0) }
            switch group {
            case "weekly": label = "Weekly · " + (model ?? (kind == "weekly_all" ? "all models" : (scopeKey?.capitalized ?? "scoped")))
            case _ where isSession: label = "Current session" + (model.map { " · \($0)" } ?? "")
            default: label = (group.isEmpty ? kind : group).replacingOccurrences(of: "_", with: " ").capitalized + (model.map { " · \($0)" } ?? "")
            }
            let id = kind == "weekly_all" ? "seven_day" : kind + (scopeKey.map { "_" + $0 } ?? "")
            out.append(PlanLimit(id: id, label: label, percent: pct, resetsAt: (l["resets_at"] as? String).flatMap(parseISO)))
        }
        // The older top-level "five_hour" field is the session limit; use it if the list didn't name one.
        if !out.contains(where: { $0.label.hasPrefix("Current session") }),
           let v = j["five_hour"] as? [String: Any], let u = (v["utilization"] as? NSNumber)?.doubleValue {
            out.insert(PlanLimit(id: "five_hour", label: "Current session", percent: u,
                                 resetsAt: (v["resets_at"] as? String).flatMap(parseISO)), at: 0)
        }
        return out
    }
    let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]
    var out: [PlanLimit] = []
    for (key, value) in j where key != "extra_usage" {
        guard let v = value as? [String: Any], let u = (v["utilization"] as? NSNumber)?.doubleValue else { continue }
        out.append(PlanLimit(id: key, label: limitLabel(key), percent: u, resetsAt: (v["resets_at"] as? String).flatMap(parseISO)))
    }
    out.sort { (order.firstIndex(of: $0.id) ?? 99, $0.id) < (order.firstIndex(of: $1.id) ?? 99, $1.id) }
    return out
}

/// The login stores the plan as e.g. "max" with tier "default_claude_max_20x"; Claude shows that as "Ultra".
func planName(_ type: String?, tier: String?) -> String? {
    if let tier, tier.contains("20x") { return "Ultra" }
    return type?.capitalized
}

func limitLabel(_ key: String) -> String {
    switch key {
    case "five_hour": return "Current session"
    case "seven_day": return "Weekly · all models"
    case "seven_day_opus": return "Weekly · Opus"
    case "seven_day_sonnet": return "Weekly · Sonnet"
    default:
        return key.replacingOccurrences(of: "seven_day", with: "weekly")
            .replacingOccurrences(of: "_", with: " ").capitalized
    }
}

func parseISO(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

func resetText(_ d: Date?) -> String {
    guard let d else { return "" }
    let left = d.timeIntervalSinceNow
    if left <= 0 { return "Resetting" }
    if left < 20 * 3600 { return "Resets in \(shortDuration(left))" }
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEE HH:mm")
    return "Resets \(f.string(from: d))"
}

func limitColor(_ pct: Double) -> Color {
    if pct >= 90 { return Color(red: 1.0, green: 0.38, blue: 0.36) }
    if pct >= 75 { return Color(red: 1.0, green: 0.68, blue: 0.25) }
    return Color(red: 0.36, green: 0.60, blue: 1.0)
}

// MARK: - Island geometry / UI state

enum IslandPage: Int, CaseIterable {
    case sessions, usage
    var title: String {
        switch self {
        case .sessions: return "Sessions"
        case .usage: return "Usage"
        }
    }
}

final class IslandUI: ObservableObject {
    @Published var hovering = false
    @Published var forceExpanded = false
    @Published var notchW: CGFloat = 200
    @Published var notchH: CGFloat = 32
    @Published var page: IslandPage = .sessions
    @Published var pageForward = true

    static let wing: CGFloat = 40
    static let expandedW: CGFloat = 540
    static let expandedContentH: CGFloat = 108

    func isExpanded(_ store: SessionStore) -> Bool { hovering || forceExpanded || store.peek != nil }

    func size(_ store: SessionStore) -> CGSize {
        if isExpanded(store) { return CGSize(width: Self.expandedW, height: notchH + Self.expandedContentH) }
        let wings = store.activeCount > 0 ? Self.wing * 2 : 0
        return CGSize(width: notchW + wings, height: notchH)
    }

    func go(_ p: IslandPage) {
        guard p != page else { return }
        pageForward = p.rawValue > page.rawValue
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { page = p }
    }

    func step(_ delta: Int) {
        let n = IslandPage.allCases.count
        go(IslandPage(rawValue: min(max(page.rawValue + delta, 0), n - 1))!)
    }

    func measure(_ screen: NSScreen) {
        if screen.safeAreaInsets.top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notchW = screen.frame.width - l.width - r.width
            notchH = screen.safeAreaInsets.top
        } else {
            notchW = 190
            let bar = screen.frame.maxY - screen.visibleFrame.maxY
            notchH = bar > 10 ? bar : 30
        }
    }
}

// MARK: - Views

struct NotchShape: Shape {
    var bottomRadius: CGFloat
    var ear: CGFloat = 7

    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in r: CGRect) -> Path {
        var p = Path()
        let e = ear, w = r.width, h = r.height
        let br = min(bottomRadius, (h - e) / 2, (w - 2 * e) / 2)
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: e, y: e), control: CGPoint(x: e, y: 0))
        p.addLine(to: CGPoint(x: e, y: h - br))
        p.addQuadCurve(to: CGPoint(x: e + br, y: h), control: CGPoint(x: e, y: h))
        p.addLine(to: CGPoint(x: w - e - br, y: h))
        p.addQuadCurve(to: CGPoint(x: w - e, y: h - br), control: CGPoint(x: w - e, y: h))
        p.addLine(to: CGPoint(x: w - e, y: e))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - e, y: 0))
        p.closeSubpath()
        return p
    }
}

/// A generic 8-ray spark, spinning while Claude works.
struct SparkShape: Shape {
    var rays = 8
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY), outer = min(r.width, r.height) / 2, inner = outer * 0.28
        for i in 0..<rays {
            let a = Double(i) / Double(rays) * 2 * .pi
            let len = i % 2 == 0 ? outer : outer * 0.78
            p.move(to: CGPoint(x: c.x + cos(a) * inner, y: c.y + sin(a) * inner))
            p.addLine(to: CGPoint(x: c.x + cos(a) * len, y: c.y + sin(a) * len))
        }
        return p
    }
}

struct Spark: View {
    var color: Color
    var spinning: Bool
    var size: CGFloat
    var body: some View {
        TimelineView(.animation(paused: !spinning)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            SparkShape()
                .stroke(color, style: StrokeStyle(lineWidth: size * 0.14, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(spinning ? t.truncatingRemainder(dividingBy: 3) / 3 * 360 : 0))
                .scaleEffect(spinning ? 0.9 + 0.1 * sin(t * 4) : 1)
        }
    }
}

struct StateGlyph: View {
    var state: SessionState
    var size: CGFloat
    var tint: Color? = nil
    var body: some View {
        let c = tint ?? state.color
        switch state {
        case .working: Spark(color: c, spinning: true, size: size)
        case .attention: Image(systemName: "exclamationmark.bubble.fill").font(.system(size: size * 0.9)).foregroundStyle(c)
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: size * 0.9)).foregroundStyle(c)
        case .idle: Spark(color: c, spinning: false, size: size)
        }
    }
}

struct IslandRoot: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var usage: UsageScanner
    @ObservedObject var plan: PlanFetcher
    @ObservedObject var ui: IslandUI
    var onOpen: (ClaudeSession) -> Void

    var body: some View {
        let expanded = ui.isExpanded(store)
        let size = ui.size(store)
        let accent: Color = switch ui.page {
        case .sessions: store.top?.state.color ?? SessionState.idle.color
        case .usage: SessionState.working.color
        }
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                NotchShape(bottomRadius: expanded ? 24 : 10).fill(Color.black)
                if expanded {
                    // A soft glow of the current accent colour, rising from the bottom edge.
                    EllipticalGradient(colors: [accent.opacity(0.24), accent.opacity(0.06), .clear],
                                       center: .bottom, startRadiusFraction: 0, endRadiusFraction: 0.62)
                        .allowsHitTesting(false)
                    NotchShape(bottomRadius: 24)
                        .stroke(LinearGradient(colors: [.clear, .white.opacity(0.10)], startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        .allowsHitTesting(false)
                    ExpandedView(store: store, usage: usage, plan: plan, ui: ui, onOpen: onOpen)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
                } else if store.activeCount > 0 {
                    CollapsedView(store: store, ui: ui).transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(NotchShape(bottomRadius: expanded ? 24 : 10))
            .shadow(color: .black.opacity(expanded ? 0.5 : 0), radius: 20, y: 10)
            .contextMenu {
                Text(store.hooksLive ? "Hooks: live" : "Hooks: none yet (polling every second)")
                Divider()
                Button("Quit Claude Island") { NSApp.terminate(nil) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: expanded)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: store.activeCount)
        .animation(.easeInOut(duration: 0.4), value: accent)
        .preferredColorScheme(.dark)
    }
}

struct CollapsedView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var ui: IslandUI
    var body: some View {
        let state = store.top?.state ?? .idle
        HStack(spacing: 0) {
            StateGlyph(state: state, size: 15).frame(width: IslandUI.wing)
            Spacer(minLength: ui.notchW)
            Text("\(store.activeCount)")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(state.color)
                .frame(width: IslandUI.wing)
        }
        .frame(height: ui.notchH)
        .padding(.horizontal, 4)
    }
}

struct ExpandedView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var usage: UsageScanner
    @ObservedObject var plan: PlanFetcher
    @ObservedObject var ui: IslandUI
    var onOpen: (ClaudeSession) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // The strip beside the notch: page title on the left, page dots on the right.
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text(ui.page.title.uppercased()).font(.system(size: 10.5, weight: .bold)).tracking(0.8)
                        .foregroundStyle(.white.opacity(0.55))
                    if ui.page == .sessions, store.activeCount > 0 {
                        Text("\(store.activeCount)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(.white.opacity(0.75)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: ui.notchW)
                HStack(spacing: 6) {
                    ForEach(IslandPage.allCases, id: \.self) { p in
                        Capsule()
                            .fill(.white.opacity(p == ui.page ? 0.9 : 0.25))
                            .frame(width: p == ui.page ? 16 : 6, height: 6)
                            .contentShape(Rectangle().inset(by: -6))
                            .onTapGesture { ui.go(p) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 26)
            .frame(height: ui.notchH)

            ZStack {
                switch ui.page {
                case .sessions:
                    SessionsPage(store: store, onOpen: onOpen).transition(pageTransition)
                case .usage:
                    UsagePage(summary: usage.summary, plan: plan).transition(pageTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            .clipped()
        }
    }

    var pageTransition: AnyTransition {
        .asymmetric(insertion: .move(edge: ui.pageForward ? .trailing : .leading).combined(with: .opacity),
                    removal: .move(edge: ui.pageForward ? .leading : .trailing).combined(with: .opacity))
    }
}

// MARK: Sessions page

struct SessionsPage: View {
    @ObservedObject var store: SessionStore
    var onOpen: (ClaudeSession) -> Void

    var body: some View {
        let featured = store.top
        let others = store.sessions.filter { $0.id != featured?.id && $0.state != .idle }
        if let f = featured {
            HStack(alignment: .center, spacing: 14) {
                FeaturedView(session: f).frame(width: 232, alignment: .leading)
                    .contentShape(Rectangle()).onTapGesture { onOpen(f) }
                if others.isEmpty {
                    PromptView(session: f)
                } else {
                    VStack(spacing: 6) {
                        ForEach(others.prefix(2)) { s in
                            SessionRow(session: s).contentShape(Rectangle()).onTapGesture { onOpen(s) }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .overlay(alignment: .bottom) {
                if let toast = store.toast {
                    Text(toast).font(.system(size: 11, weight: .semibold)).foregroundStyle(.black)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(.white.opacity(0.9)))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        } else {
            HStack(spacing: 10) {
                Spark(color: SessionState.idle.color, spinning: false, size: 18)
                Text("No Claude sessions running").font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.6))
            }
        }
    }
}

struct FeaturedView: View {
    let session: ClaudeSession
    var body: some View {
        let c = session.state.color
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(LinearGradient(colors: [c, c.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center))
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.8)
                StateGlyph(state: session.state, size: 26, tint: .white)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            }
            .frame(width: 60, height: 60)
            .shadow(color: c.opacity(0.45), radius: 12)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                Text([session.project, session.branch].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                Text(session.activity).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                    .padding(.top, 3)
                Elapsed(since: session.since, prefix: session.state.label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundStyle(c)
            }
        }
    }
}

struct SessionRow: View {
    let session: ClaudeSession
    var body: some View {
        let c = session.state.color
        HStack(spacing: 9) {
            ZStack {
                Circle().fill(c.opacity(0.18))
                StateGlyph(state: session.state, size: 11)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(session.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    Spacer(minLength: 4)
                    Elapsed(since: session.since, prefix: nil)
                        .font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.4))
                }
                Text(session.isProjectThread ? "\(session.project) · \(session.activity)" : session.activity)
                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(c.opacity(0.25), lineWidth: 0.7))
    }
}

struct PromptView: View {
    let session: ClaudeSession
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("YOUR LAST PROMPT").font(.system(size: 9.5, weight: .bold)).tracking(0.6).foregroundStyle(.white.opacity(0.35))
            Text(session.lastPrompt ?? "—").font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.85)).lineLimit(3)
            Text(session.entrypoint == "claude-desktop" || session.isProjectThread ? "Click to open Claude" : "Click to copy the resume command")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.3)).padding(.top, 1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.05)))
    }
}

struct Elapsed: View {
    let since: Date
    let prefix: String?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let d = shortDuration(ctx.date.timeIntervalSince(since))
            Text(prefix.map { "\($0) · \(d)" } ?? d).monospacedDigit()
        }
    }
}

// MARK: Usage page

struct UsagePage: View {
    let summary: UsageSummary
    @ObservedObject var plan: PlanFetcher

    var body: some View {
        if !summary.loaded {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading transcripts…").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            }
        } else {
            // The ring shows a real plan limit: the session limit if the plan has one, otherwise weekly (all models).
            let limits = plan.limits.filter { $0.id != "extra_usage" }
            let ringLimit = limits.first { $0.label.hasPrefix("Current session") } ?? limits.first { $0.id == "seven_day" }
            let other = limits.first { $0.id != ringLimit?.id && ($0.id == "seven_day" || ringLimit?.id == "seven_day") }
            HStack(spacing: 18) {
                UsageRing(limit: ringLimit, todayTokens: summary.today)
                VStack(alignment: .leading, spacing: other == nil ? 7 : 4) {
                    Meter(label: "Today", detail: "\(summary.todayReplies) replies", value: formatTokens(summary.today),
                          fraction: Double(summary.today) / Double(summary.busiestDay), color: SessionState.working.color)
                    if let other {
                        let parts = other.label.components(separatedBy: " · ")
                        Meter(label: parts[0], detail: parts.count > 1 ? parts[1] : nil, value: "\(Int(other.percent.rounded()))%",
                              fraction: other.percent / 100, color: limitColor(other.percent))
                    }
                    Meter(label: "Last 7 days", detail: nil, value: formatTokens(summary.week), fraction: nil, color: .white)
                    ModelSplit(models: summary.models)
                }
                .onAppear { plan.fetchIfStale() }
                .frame(width: 160, alignment: .leading)
                WeekBars(summary: summary)
            }
        }
    }
}

/// A plan limit as a ring (% used, real reset time from Anthropic). Without plan data it shows today's tokens.
struct UsageRing: View {
    let limit: PlanLimit?
    let todayTokens: Int
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let frac = limit.map { min(max($0.percent / 100, 0), 1) } ?? 0
            let c = limit.map { limitColor($0.percent) } ?? SessionState.working.color
            let parts = limit?.label.components(separatedBy: " · ") ?? []
            VStack(spacing: 4) {
                ZStack {
                    Circle().stroke(.white.opacity(0.09), lineWidth: 7)
                    Circle()
                        .trim(from: 0, to: frac)
                        .stroke(AngularGradient(colors: [c.opacity(0.55), c], center: .center,
                                                startAngle: .degrees(0), endAngle: .degrees(360 * max(frac, 0.01))),
                                style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .shadow(color: c.opacity(0.5), radius: 4)
                    VStack(spacing: 0) {
                        Text(limit.map { "\(Int($0.percent.rounded()))%" } ?? formatTokens(todayTokens))
                            .font(.system(size: 16, weight: .bold, design: .rounded)).foregroundStyle(.white)
                        Text(limit == nil ? "today" : (parts.first ?? "").lowercased().replacingOccurrences(of: "current ", with: ""))
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.45))
                    }
                }
                .frame(width: 66, height: 66)
                Text(limit.map { resetText($0.resetsAt) } ?? "tokens")
                    .font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.55))
                    .fixedSize()
            }
        }
    }
}

struct Meter: View {
    let label: String
    let detail: String?
    let value: String
    let fraction: Double?
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(label.uppercased()).font(.system(size: 9.5, weight: .bold)).tracking(0.5).foregroundStyle(.white.opacity(0.4))
                if let detail {
                    Text(detail).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.3)).lineLimit(1)
                }
                Spacer(minLength: 2)
                Text(value).font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(fraction == nil ? .white : color)
            }
            if let fraction {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.09))
                        Capsule()
                            .fill(LinearGradient(colors: [color.opacity(0.7), color], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(5, g.size.width * min(fraction, 1)))
                    }
                }
                .frame(height: 5)
            }
        }
    }
}

struct ModelSplit: View {
    let models: [ModelShare]
    var body: some View {
        let total = max(models.reduce(0) { $0 + $1.tokens }, 1)
        let shown = Array(models.prefix(3))
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(shown) { m in
                        Capsule().fill(modelColor(m.name))
                            .frame(width: max(3, (g.size.width - CGFloat(shown.count - 1) * 2) * CGFloat(m.tokens) / CGFloat(total)))
                    }
                }
            }
            .frame(height: 5)
            HStack(spacing: 8) {
                ForEach(shown) { m in
                    HStack(spacing: 3) {
                        Circle().fill(modelColor(m.name)).frame(width: 5, height: 5)
                        Text(m.name.components(separatedBy: " ").first ?? m.name)
                            .font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
            .lineLimit(1)
        }
    }
}

struct WeekBars: View {
    let summary: UsageSummary
    var body: some View {
        let peak = Double(summary.busiestDay)
        HStack(alignment: .bottom, spacing: 10) {
            ForEach(0..<7, id: \.self) { i in
                let isToday = i == 6
                VStack(spacing: 4) {
                    ZStack(alignment: .bottom) {
                        Capsule().fill(.white.opacity(0.06))
                        Capsule()
                            .fill(isToday
                                  ? AnyShapeStyle(LinearGradient(colors: [Color(red: 1, green: 0.72, blue: 0.5), SessionState.working.color], startPoint: .top, endPoint: .bottom))
                                  : AnyShapeStyle(Color.white.opacity(0.28)))
                            .frame(height: max(4, 62 * Double(summary.days[i]) / peak))
                            .shadow(color: isToday ? SessionState.working.color.opacity(0.6) : .clear, radius: 5)
                    }
                    .frame(width: 15, height: 62)
                    Text(summary.dayLabels[i]).font(.system(size: 9, weight: isToday ? .bold : .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(isToday ? 0.9 : 0.4))
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Window

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = SessionStore()
    let threads = ProjectThreadsFetcher()
    let ui = IslandUI()
    let server = HookServer()
    let usage = UsageScanner()
    let plan = PlanFetcher()
    var scrollAccum: CGFloat = 0
    var scrollLockedUntil = Date.distantPast
    var panel: IslandPanel!
    var tracker: Timer?
    var collapseWork: DispatchWorkItem?

    static let panelSize = CGSize(width: 760, height: 260)

    func applicationDidFinishLaunching(_ note: Notification) {
        let args = CommandLine.arguments
        if args.contains("--refresh-login") {
            let before = ClaudeLogin.expiresAt()
            let ok = ClaudeLogin.renew(force: true) != nil
            let after = ClaudeLogin.expiresAt()
            print("renewed: \(ok); expiry before: \(before.map { "\($0)" } ?? "-"); after: \(after.map { "\($0)" } ?? "-")")
            exit(ok ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            snapshot(to: args[i + 1], demo: args.contains("--demo"))
            NSApp.terminate(nil)
            return
        }

        panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let host = FirstMouseHostingView(rootView: IslandRoot(store: store, usage: usage, plan: plan, ui: ui, onOpen: { [weak self] in self?.open($0) }))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        panel.contentView = host
        position()
        panel.orderFrontRegardless()

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.position() } }

        if args.contains("--expanded") { ui.forceExpanded = true }
        server.onEvent = { [weak self] in self?.store.handleHook($0) }
        server.start()
        store.start(demo: args.contains("--demo"))
        if args.contains("--demo") { usage.loadDemo(); plan.loadDemo() } else {
            usage.start(); plan.start()
            threads.onUpdate = { [weak self] in self?.store.setProjectThreads($0) }
            threads.start()
        }

        // Two-finger swipe (or scroll wheel) over the open island flips pages.
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            self?.handleScroll(e)
            return e
        }

        tracker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.trackMouse() } }
    }

    var screen: NSScreen { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0] }

    func position() {
        let s = screen
        ui.measure(s)
        let size = Self.panelSize
        panel.setFrame(NSRect(x: s.frame.midX - size.width / 2, y: s.frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    /// The island only takes the mouse where it is actually drawn; the rest of the panel is click-through.
    func trackMouse() {
        let s = screen
        let size = ui.size(store)
        let rect = NSRect(x: s.frame.midX - size.width / 2, y: s.frame.maxY - size.height, width: size.width, height: size.height)
        let inside = rect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        panel.ignoresMouseEvents = !inside

        if inside {
            collapseWork?.cancel(); collapseWork = nil
            if !ui.hovering { ui.hovering = true; store.clearPeek() }
        } else if ui.hovering, collapseWork == nil {
            let work = DispatchWorkItem { [weak self] in self?.ui.hovering = false; self?.collapseWork = nil }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
    }

    func handleScroll(_ e: NSEvent) {
        guard ui.hovering, e.momentumPhase.isEmpty else { return }
        if e.phase == .began { scrollAccum = 0 }
        guard Date() >= scrollLockedUntil else { return }
        let dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        scrollAccum += abs(dx) >= abs(dy) ? -dx : -dy
        let threshold: CGFloat = e.hasPreciseScrollingDeltas ? 40 : 3
        if abs(scrollAccum) >= threshold {
            ui.step(scrollAccum > 0 ? 1 : -1)
            scrollAccum = 0
            scrollLockedUntil = Date().addingTimeInterval(0.55)
        }
    }

    func open(_ s: ClaudeSession) {
        if s.entrypoint == "claude-desktop" || s.isProjectThread,
           let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        let cmd = "cd '\(s.cwd.replacingOccurrences(of: "'", with: "'\\''"))' && claude --resume \(s.id)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        store.toast = "Resume command copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in self?.store.toast = nil }
    }

    /// Renders the expanded and collapsed island to a PNG (used to check the design without the notch).
    func snapshot(to path: String, demo: Bool) {
        store.start(demo: demo)
        if demo { usage.loadDemo(); plan.loadDemo() } else {
            usage.computeNow(); plan.fetchNow()
            if let t = ProjectThreadsFetcher.load() { store.setProjectThreads(t) }
        }
        ui.notchW = 200; ui.notchH = 32
        func render(_ expanded: Bool, _ page: IslandPage = .sessions) -> NSImage? {
            ui.forceExpanded = expanded
            ui.page = page
            let view = IslandRoot(store: store, usage: usage, plan: plan, ui: ui, onOpen: { _ in })
                .frame(width: Self.panelSize.width, height: Self.panelSize.height)
                .background(LinearGradient(colors: [Color(red: 0.42, green: 0.55, blue: 0.62), Color(red: 0.75, green: 0.82, blue: 0.84)], startPoint: .top, endPoint: .bottom))
            let r = ImageRenderer(content: view)
            r.scale = 2
            return r.nsImage
        }
        let images = [render(true, .sessions), render(true, .usage), render(false)].compactMap { $0 }
        guard images.count == 3 else { return }
        // Crop each to the top 150pt so the three states stack compactly.
        let w = images[0].size.width, h: CGFloat = 150
        let out = NSImage(size: NSSize(width: w, height: h * CGFloat(images.count)))
        out.lockFocus()
        for (i, img) in images.enumerated() {
            img.draw(in: NSRect(x: 0, y: h * CGFloat(images.count - 1 - i), width: w, height: h),
                     from: NSRect(x: 0, y: img.size.height - h, width: w, height: h), operation: .copy, fraction: 1)
        }
        out.unlockFocus()
        if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

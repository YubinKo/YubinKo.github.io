// Claude Usage — macOS 메뉴 막대 앱 (의존성 없음)
// 실행: swift ClaudeUsage.swift   (또는 ./run.sh)
// ~/.claude/projects/**/*.jsonl (Claude Code 로그)을 읽어 토큰 사용량을 집계합니다.
import Cocoa

struct Entry { let date: Date; let model: String; let tokens: Int }

func claudeRoots() -> [URL] {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
        return env.split(separator: ",").map { URL(fileURLWithPath: String($0)).appendingPathComponent("projects") }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [home.appendingPathComponent(".claude/projects"),
            home.appendingPathComponent(".config/claude/projects")]
}

func loadEntries(since: Date) -> [Entry] {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let iso2 = ISO8601DateFormatter()
    var seen = Set<String>()
    var out: [Entry] = []
    let fm = FileManager.default
    for root in claudeRoots() {
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
        for case let url as URL in en where url.pathExtension == "jsonl" {
            if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m < since { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                guard line.contains("\"usage\""),
                      let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let msg = obj["message"] as? [String: Any],
                      let usage = msg["usage"] as? [String: Any],
                      let ts = obj["timestamp"] as? String,
                      let date = iso.date(from: ts) ?? iso2.date(from: ts), date >= since else { continue }
                let key = "\(msg["id"] ?? "")|\(obj["requestId"] ?? "")"
                if key != "|" { if seen.contains(key) { continue }; seen.insert(key) }
                func n(_ k: String) -> Int { (usage[k] as? NSNumber)?.intValue ?? 0 }
                let total = n("input_tokens") + n("output_tokens") + n("cache_creation_input_tokens") + n("cache_read_input_tokens")
                out.append(Entry(date: date, model: (msg["model"] as? String) ?? "unknown", tokens: total))
            }
        }
    }
    return out
}

func fmt(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.2fB", Double(n) / 1e9)
    case 1_000_000...: return String(format: "%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "%.1fK", Double(n) / 1e3)
    default: return "\(n)"
    }
}

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "Claude …"
        refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    @objc func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let now = Date()
            let cal = Calendar.current
            let entries = loadEntries(since: now.addingTimeInterval(-30 * 86400))
            func sum(_ from: Date, _ list: [Entry]? = nil) -> Int { (list ?? entries).filter { $0.date >= from }.reduce(0) { $0 + $1.tokens } }
            let today0 = cal.startOfDay(for: now)
            let h5 = sum(now.addingTimeInterval(-5 * 3600))
            let today = sum(today0)
            let d7 = sum(now.addingTimeInterval(-7 * 86400))
            let d30 = sum(now.addingTimeInterval(-30 * 86400))
            var byModel: [String: Int] = [:]
            for e in entries where e.date >= today0 { byModel[e.model, default: 0] += e.tokens }

            DispatchQueue.main.async {
                self.item.button?.title = "Claude \(fmt(today))"
                let menu = NSMenu()
                func add(_ s: String) { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
                add("최근 5시간: \(fmt(h5)) 토큰")
                add("오늘: \(fmt(today)) 토큰")
                add("최근 7일: \(fmt(d7)) 토큰")
                add("최근 30일: \(fmt(d30)) 토큰")
                if !byModel.isEmpty {
                    menu.addItem(.separator())
                    add("오늘 모델별")
                    for (m, t) in byModel.sorted(by: { $0.value > $1.value }) { add("  \(m): \(fmt(t))") }
                }
                menu.addItem(.separator())
                let r = NSMenuItem(title: "새로고침", action: #selector(self.refresh), keyEquivalent: "r"); r.target = self; menu.addItem(r)
                menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
                self.item.menu = menu
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()

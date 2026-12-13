// Claude Usage — macOS 메뉴 막대 앱 (의존성 없음)
// ~/.claude/projects/**/*.jsonl (Claude Code 로그)을 읽어 토큰 사용량을 집계합니다.
// 5시간/주간/월간 한도 대비 진행률, 리셋 시각, 가동 중 세션 Top3 를 보여줍니다.
import Cocoa

struct Entry { let date: Date; let model: String; let tokens: Int; let session: String; let project: String }

func claudeRoots() -> [URL] {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
        return env.split(separator: ",").map { URL(fileURLWithPath: String($0)).appendingPathComponent("projects") }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [home.appendingPathComponent(".claude/projects"),
            home.appendingPathComponent(".config/claude/projects")]
}

// 캐시 읽기(cache_read)는 한도에 거의 영향이 없고 값이 매우 커서 제외합니다.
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
            let session = url.deletingPathExtension().lastPathComponent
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
                let total = n("input_tokens") + n("output_tokens") + n("cache_creation_input_tokens")
                let cwd = (obj["cwd"] as? String) ?? ""
                let project = cwd.isEmpty ? "unknown" : URL(fileURLWithPath: cwd).lastPathComponent
                out.append(Entry(date: date, model: (msg["model"] as? String) ?? "unknown",
                                 tokens: total, session: session, project: project))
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

func bar(_ p: Double, width: Int = 20) -> String {
    let filled = max(0, min(width, Int((min(p, 1.0) * Double(width)).rounded())))
    return String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
}

func pctColor(_ p: Double) -> NSColor { p >= 0.9 ? .systemRed : (p >= 0.7 ? .systemOrange : .systemGreen) }

// "↻ 12/17(목) 14:00 · 4일 3시간 후"
func resetText(_ d: Date?, now: Date) -> String {
    guard let d = d else { return "↻ 다음 사용 시 시작" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "ko_KR")
    f.dateFormat = "M/d(E) HH:mm"
    let secs = max(0, Int(d.timeIntervalSince(now)))
    let days = secs / 86400, hours = (secs % 86400) / 3600, mins = (secs % 3600) / 60
    let remain = days > 0 ? "\(days)일 \(hours)시간 후" : (hours > 0 ? "\(hours)시간 \(mins)분 후" : "\(mins)분 후")
    return "↻ \(f.string(from: d)) · \(remain)"
}

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    // 한도(백만 토큰). 메뉴의 "한도 설정…" 에서 변경. 본인 플랜에 맞게 조정하세요.
    var weeklyM: Double {
        get { let v = UserDefaults.standard.double(forKey: "weeklyM"); return v > 0 ? v : 40 }
        set { UserDefaults.standard.set(newValue, forKey: "weeklyM") }
    }
    var monthlyM: Double {
        get { let v = UserDefaults.standard.double(forKey: "monthlyM"); return v > 0 ? v : 150 }
        set { UserDefaults.standard.set(newValue, forKey: "monthlyM") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "Claude …"
        refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    @objc func editLimits() {
        let a = NSAlert()
        a.messageText = "사용 한도 설정"
        a.informativeText = "백만(M) 토큰 단위. 주간=첫 사용부터 7일, 월간=달력 기준 한 달."
        let w = NSTextField(frame: NSRect(x: 0, y: 30, width: 220, height: 24))
        w.placeholderString = "주간 한도 (M)"; w.stringValue = "\(weeklyM)"
        let m = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        m.placeholderString = "월간 한도 (M)"; m.stringValue = "\(monthlyM)"
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 58))
        v.addSubview(w); v.addSubview(m)
        a.accessoryView = v
        a.addButton(withTitle: "저장"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            if let x = Double(w.stringValue), x > 0 { weeklyM = x }
            if let x = Double(m.stringValue), x > 0 { monthlyM = x }
            refresh()
        }
    }

    @objc func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let now = Date()
            let cal = Calendar.current
            let entries = loadEntries(since: now.addingTimeInterval(-32 * 86400))
            func sum(_ from: Date) -> Int { entries.filter { $0.date >= from }.reduce(0) { $0 + $1.tokens } }

            // 리셋 주기(Claude 방식 근사): 첫 사용 시점부터 len 동안이 한 주기,
            // 끝난 뒤 첫 사용부터 새 주기가 시작됩니다. 주기가 끝났으면 사용량 0.
            let dates = entries.map { $0.date }.sorted()
            func period(_ len: TimeInterval) -> (used: Int, reset: Date?) {
                var start: Date? = nil
                for d in dates {
                    if let s = start, d < s.addingTimeInterval(len) { continue }
                    start = d
                }
                guard let s = start, s.addingTimeInterval(len) > now else { return (0, nil) }
                return (sum(s), s.addingTimeInterval(len))
            }
            let p5 = period(5 * 3600)
            let pw = period(7 * 86400)
            let month = cal.dateInterval(of: .month, for: now)
            let h5 = p5.used, d7 = pw.used
            let d30 = month.map { sum($0.start) } ?? 0

            // 가동 중 세션: 최근 30분 내 활동이 있는 세션. 최근 5시간 토큰 기준 Top3.
            let activeCut = now.addingTimeInterval(-30 * 60)
            let winCut = now.addingTimeInterval(-5 * 3600)
            var sess: [String: (project: String, tokens: Int, last: Date)] = [:]
            for e in entries {
                var s = sess[e.session] ?? (e.project, 0, .distantPast)
                if e.date >= winCut { s.tokens += e.tokens }
                if e.date > s.last { s.last = e.date }
                sess[e.session] = s
            }
            let top = sess.filter { $0.value.last >= activeCut && $0.value.tokens > 0 }
                .sorted { $0.value.tokens > $1.value.tokens }.prefix(3)

            DispatchQueue.main.async {
                let wLimit = self.weeklyM * 1e6, mLimit = self.monthlyM * 1e6
                let wp = Double(d7) / wLimit, mp = Double(d30) / mLimit
                self.item.button?.title = String(format: "Claude 주 %.0f%%", wp * 100)

                let menu = NSMenu()
                menu.autoenablesItems = false
                func line(_ s: String, color: NSColor = .labelColor, mono: Bool = false, faint: String = "") {
                    let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
                    let at = NSMutableAttributedString(string: s, attributes: [
                        .font: mono ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) : NSFont.menuFont(ofSize: 13),
                        .foregroundColor: color])
                    if !faint.isEmpty {
                        at.append(NSAttributedString(string: "   " + faint, attributes: [
                            .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor]))
                    }
                    i.attributedTitle = at
                    menu.addItem(i)
                }
                func gauge(_ title: String, _ used: Int, _ limitM: Double, _ p: Double, _ reset: Date?) {
                    line("\(title)  \(fmt(used)) / \(fmt(Int(limitM * 1e6)))", faint: resetText(reset, now: now))
                    line("\(bar(p)) \(String(format: "%.1f%%", p * 100))", color: pctColor(p), mono: true)
                }
                gauge("주간", d7, self.weeklyM, wp, pw.reset)
                menu.addItem(.separator())
                gauge("월간", d30, self.monthlyM, mp, month?.end)
                menu.addItem(.separator())
                line("5시간 세션: \(fmt(h5)) 토큰", color: .secondaryLabelColor, faint: resetText(p5.reset, now: now))

                menu.addItem(.separator())
                line("가동 중 세션 Top 3 (최근 5시간)", color: .secondaryLabelColor)
                if top.isEmpty {
                    line("  가동 중인 세션 없음", color: .secondaryLabelColor)
                } else {
                    for (i, kv) in top.enumerated() {
                        let id = String(kv.key.prefix(6))
                        line("  \(i + 1). \(kv.value.project) (\(id))  \(fmt(kv.value.tokens))")
                    }
                }

                menu.addItem(.separator())
                let l = NSMenuItem(title: "한도 설정…", action: #selector(self.editLimits), keyEquivalent: ","); l.target = self; menu.addItem(l)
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

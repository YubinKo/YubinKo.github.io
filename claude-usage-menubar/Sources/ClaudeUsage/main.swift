// Claude Usage — macOS 메뉴 막대 앱 (의존성 없음)
// ~/.claude/projects/**/*.jsonl (Claude Code 로그)로 추정한
//  - 주간 한도 대비 사용률(%) + 진행 막대
//  - 리셋까지 남은 시간 (매주 월요일 11:00)
//  - 이번 주 사용량 Top 3 채팅
// 을 메뉴 막대에 보여줍니다.
import Cocoa

struct Entry { let date: Date; let tokens: Int; let session: String; let project: String }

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
                out.append(Entry(date: date, tokens: total, session: session, project: project))
            }
        }
    }
    return out
}

func approx(_ n: Int) -> String {
    switch n {
    case 1_000_000...: return String(format: "≈%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "≈%.0fK", Double(n) / 1e3)
    default: return "≈\(n)"
    }
}

func bar(_ p: Double, width: Int = 24) -> String {
    let filled = max(0, min(width, Int((min(p, 1.0) * Double(width)).rounded())))
    return String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
}

func pctColor(_ p: Double) -> NSColor { p >= 0.9 ? .systemRed : (p >= 0.7 ? .systemOrange : .systemGreen) }

// "↻ 12/14(월) 11:00 · 15시간 0분 후" / "4일 3시간 후"
func resetText(_ d: Date, now: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "ko_KR")
    f.dateFormat = "M/d(E) HH:mm"
    let secs = max(0, Int(d.timeIntervalSince(now)))
    let days = secs / 86400, hours = (secs % 86400) / 3600, mins = (secs % 3600) / 60
    let remain = days > 0 ? "\(days)일 \(hours)시간 후" : "\(hours)시간 \(mins)분 후"
    return "↻ \(f.string(from: d)) · \(remain)"
}

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    // 주간 한도(백만 토큰, 이 Mac 로그 기준 추정치).
    // 기본값: claude.ai 사용량 화면의 79%(2026-12-13 19:55) 시점에 이 Mac 로그 31.0만 토큰 → 0.393M.
    // 웹/모바일 사용량은 로컬 로그에 없어서 실제 %와 차이가 납니다. "한도 설정…"에서 보정하세요.
    var weeklyM: Double {
        get { let v = UserDefaults.standard.double(forKey: "weeklyM"); return v > 0 ? v : 0.393 }
        set { UserDefaults.standard.set(newValue, forKey: "weeklyM") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "Claude …"
        refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    @objc func editLimits() {
        let a = NSAlert()
        a.messageText = "주간 한도 보정"
        a.informativeText = "백만(M) 토큰 단위. claude.ai 사용량 화면의 %와 메뉴의 %가 같아지도록 조정하세요."
        let w = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        w.placeholderString = "주간 한도 (M)"; w.stringValue = "\(weeklyM)"
        a.accessoryView = w
        a.addButton(withTitle: "저장"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn, let x = Double(w.stringValue), x > 0 {
            weeklyM = x
            refresh()
        }
    }

    @objc func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let now = Date()
            let cal = Calendar.current
            // 주간 한도: 매주 월요일 오전 11:00 리셋 (claude.ai 사용량 화면 기준)
            let weekStart = cal.nextDate(after: now, matching: DateComponents(hour: 11, minute: 0, weekday: 2),
                                         matchingPolicy: .nextTime, direction: .backward) ?? now.addingTimeInterval(-7 * 86400)
            let reset = cal.date(byAdding: .day, value: 7, to: weekStart) ?? now.addingTimeInterval(7 * 86400)
            let entries = loadEntries(since: weekStart)
            let used = entries.reduce(0) { $0 + $1.tokens }
            let limit = self.weeklyM * 1e6
            let p = Double(used) / limit

            // 이번 주 사용량 Top 3 채팅. 최근 30분 내 활동이 있으면 ● (가동 중)
            var sess: [String: (project: String, tokens: Int, last: Date)] = [:]
            for e in entries {
                var s = sess[e.session] ?? (e.project, 0, .distantPast)
                s.tokens += e.tokens
                if e.date > s.last { s.last = e.date }
                sess[e.session] = s
            }
            let top = sess.filter { $0.value.tokens > 0 }.sorted { $0.value.tokens > $1.value.tokens }.prefix(3)
            let activeCut = now.addingTimeInterval(-30 * 60)

            DispatchQueue.main.async {
                self.item.button?.title = String(format: "Claude 주 %.0f%%", p * 100)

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
                line("주간 한도  \(String(format: "%.0f%%", p * 100))", faint: resetText(reset, now: now))
                line("\(bar(p)) \(String(format: "%.1f%%", p * 100))", color: pctColor(p), mono: true)
                line("이 Mac의 Claude Code 로그 기준 추정치", color: .tertiaryLabelColor)

                menu.addItem(.separator())
                line("이번 주 사용량 Top 3 채팅", color: .secondaryLabelColor)
                if top.isEmpty {
                    line("  이번 주 사용 기록 없음", color: .secondaryLabelColor)
                } else {
                    for (i, kv) in top.enumerated() {
                        let live = kv.value.last >= activeCut ? "●" : "○"
                        let share = Int((Double(kv.value.tokens) / limit * 100).rounded())
                        line("\(live) \(i + 1). \(kv.value.project) (\(kv.key.prefix(6)))  \(approx(kv.value.tokens)) · 주간의 약 \(share)%")
                    }
                    line("  ● 최근 30분 내 활동", color: .tertiaryLabelColor)
                }

                menu.addItem(.separator())
                let l = NSMenuItem(title: "한도 보정…", action: #selector(self.editLimits), keyEquivalent: ","); l.target = self; menu.addItem(l)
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

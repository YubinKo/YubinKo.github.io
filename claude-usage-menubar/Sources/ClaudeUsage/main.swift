// Claude Usage — macOS 메뉴 막대 앱 (의존성 없음)
//
//  - 주간 한도: claude.ai 계정의 실제 사용률(%)과 리셋 시각 (Claude Code 로그인 정보로 조회)
//              조회 실패 시 이 Mac의 Claude Code 로그로 추정
//  - 월간 한도: 구독 플랜에는 월간 토큰 한도가 없어서 "주간 한도 × 이번 달 일수/7" 을 월 한도로 보고 추정.
//              유료 추가 사용량(Extra usage)을 켜 두었다면 그 월 한도 대비 사용률도 표시
//  - 리셋까지 남은 일/시간
//  - 이번 주 이 Mac에서 토큰을 가장 많이 쓴 작업(Claude Code 세션) Top 3
import Cocoa

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let work = DispatchQueue(label: "claude-usage.work", qos: .utility)
    let logs = LogStore()
    let defaults = UserDefaults.standard

    // work 큐에서만 접근
    var creds: Credentials?
    var credsRetryAt = Date.distantPast
    var official: Official?
    var officialError: OfficialError?
    var nextOfficialFetch = Date.distantPast
    var busy = false   // 메인 스레드에서만 접근

    // MARK: 설정값

    /// 월 시작일 (결제일). 기본 1일.
    var billingDay: Int {
        get { let v = defaults.integer(forKey: "billingDay"); return (1...31).contains(v) ? v : 1 }
        set { defaults.set(newValue, forKey: "billingDay") }
    }
    /// 월간 한도 직접 지정(M 토큰). 0이면 자동 (주간 한도 × 이번 달 일수/7).
    var monthlyOverrideM: Double {
        get { defaults.double(forKey: "monthlyOverrideM") }
        set { defaults.set(newValue, forKey: "monthlyOverrideM") }
    }
    /// 이 Mac 로그 기준 주간 한도(토큰). 공식 % 를 받을 때마다 자동 보정되고, 수동으로도 지정 가능.
    /// 기본값 0.393M: 2026-12-13 claude.ai 화면 79% 시점에 이 Mac 로그 31.0만 토큰이었던 값.
    var weeklyCapTokens: Double {
        get { let v = defaults.double(forKey: "weeklyCapTokens"); return v > 0 ? v : 393_000 }
        set { defaults.set(newValue, forKey: "weeklyCapTokens") }
    }
    var lastWeeklyReset: Date? {
        get { defaults.object(forKey: "lastWeeklyReset") as? Date }
        set { defaults.set(newValue, forKey: "lastWeeklyReset") }
    }
    var plan: String {
        get { defaults.string(forKey: "plan") ?? "" }
        set { defaults.set(newValue, forKey: "plan") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "Claude …"
        refresh(force: false)
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh(force: false) }
        RunLoop.main.add(t, forMode: .common)   // 메뉴가 열려 있어도 갱신
    }

    @objc func manualRefresh() {
        refresh(force: true)
    }

    // MARK: 데이터 갱신

    func refresh(force: Bool) {
        guard !busy else { return }
        busy = true
        work.async {
            let now = Date()
            self.updateOfficial(now: now, force: force)
            let snap = self.compute(now: now)
            DispatchQueue.main.async {
                self.render(snap, now: now)
                self.busy = false
            }
        }
    }

    /// 공식 사용량은 5분마다만 조회 (엔드포인트 제한 회피). 키체인 거부/로그인 없음이면 30분 뒤 재시도.
    func updateOfficial(now: Date, force: Bool) {
        guard force || now >= nextOfficialFetch else { return }
        if creds == nil || (creds?.expiresAt.map { $0 < now } ?? false) {
            if force || now >= credsRetryAt {
                creds = readCredentials()
                if let c = creds { plan = c.plan } else { credsRetryAt = now.addingTimeInterval(30 * 60) }
            }
        }
        guard let c = creds else {
            officialError = .noCredentials
            nextOfficialFetch = now.addingTimeInterval(5 * 60)
            return
        }
        switch fetchOfficial(c, now: now) {
        case .success(let o):
            official = o
            officialError = nil
            nextOfficialFetch = now.addingTimeInterval(5 * 60)
            if let r = o.weekly?.resetsAt { lastWeeklyReset = r }
        case .failure(let e):
            officialError = e
            switch e {
            case .expired, .unauthorized:
                creds = nil                 // Claude Code가 토큰을 갱신했을 수 있으니 다음에 다시 읽음
                credsRetryAt = .distantPast
                nextOfficialFetch = now.addingTimeInterval(2 * 60)
            case .rateLimited:
                nextOfficialFetch = now.addingTimeInterval(15 * 60)
            default:
                nextOfficialFetch = now.addingTimeInterval(5 * 60)
            }
        }
    }

    struct Snapshot {
        var plan: String
        var official: Official?          // 30분 넘은 값은 버림
        var officialError: OfficialError?
        var weeklyPct: Double
        var weeklyIsOfficial: Bool
        var weekReset: Date
        var monthPct: Double
        var monthStart: Date
        var monthEnd: Date
        var monthTokens: Int
        var monthCap: Double
        var weekTokens: Int
        var top: [TaskUsage]
    }

    func compute(now: Date) -> Snapshot {
        let fresh = official.flatMap { now.timeIntervalSince($0.fetchedAt) < 30 * 60 ? $0 : nil }
        let weekReset: Date = {
            if let r = fresh?.weekly?.resetsAt, r > now { return r }
            return fallbackWeeklyReset(now: now, lastKnown: lastWeeklyReset)
        }()
        let weekStart = weekReset.addingTimeInterval(-7 * 86400)
        let (mStart, mEnd) = monthWindow(now: now, billingDay: billingDay)

        let (records, meta) = logs.load(since: min(weekStart, mStart))
        let weekTokens = records.filter { $0.date >= weekStart }.reduce(0) { $0 + $1.tokens }
        let monthTokens = records.filter { $0.date >= mStart }.reduce(0) { $0 + $1.tokens }

        // 공식 % 가 있으면 로컬 토큰 ↔ % 환산 비율을 보정 (웹/앱 사용분이 섞이면 실제보다 작게 잡힘)
        if let w = fresh?.weekly, w.pct >= 5, weekTokens > 10_000 {
            weeklyCapTokens = Double(weekTokens) / (w.pct / 100)
        }
        let weeklyPct = fresh?.weekly?.pct ?? Double(weekTokens) / weeklyCapTokens * 100

        let monthDays = mEnd.timeIntervalSince(mStart) / 86400
        let monthCap = monthlyOverrideM > 0 ? monthlyOverrideM * 1e6 : weeklyCapTokens * monthDays / 7
        let monthPct = Double(monthTokens) / monthCap * 100

        return Snapshot(plan: plan, official: fresh, officialError: officialError,
                        weeklyPct: weeklyPct, weeklyIsOfficial: fresh?.weekly != nil, weekReset: weekReset,
                        monthPct: monthPct, monthStart: mStart, monthEnd: mEnd,
                        monthTokens: monthTokens, monthCap: monthCap, weekTokens: weekTokens,
                        top: topTasks(records, meta: meta, since: weekStart))
    }

    // MARK: 화면

    func color(_ pct: Double) -> NSColor { pct >= 90 ? .systemRed : (pct >= 70 ? .systemOrange : .systemGreen) }

    func bar(_ pct: Double, width: Int = 22) -> String {
        let filled = max(0, min(width, Int((min(pct, 100) / 100 * Double(width)).rounded())))
        return String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
    }

    func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "M/d(E) HH:mm"
        return f.string(from: d)
    }

    func render(_ s: Snapshot, now: Date) {
        let wTag = s.weeklyIsOfficial ? "" : "~"
        item.button?.title = String(format: "주 %@%.0f%% · 월 %.0f%%", wTag, s.weeklyPct, s.monthPct)

        let menu = NSMenu()
        menu.autoenablesItems = false

        func line(_ text: String, color: NSColor = .labelColor, size: CGFloat = 13, mono: Bool = false,
                  faint: String = "", action: Selector? = nil, payload: Any? = nil, tip: String? = nil) {
            let i = NSMenuItem(title: text, action: action, keyEquivalent: "")
            let at = NSMutableAttributedString(string: text, attributes: [
                .font: mono ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular) : NSFont.menuFont(ofSize: size),
                .foregroundColor: color])
            if !faint.isEmpty {
                at.append(NSAttributedString(string: "   " + faint, attributes: [
                    .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            }
            i.attributedTitle = at
            if action != nil { i.target = self }
            i.representedObject = payload
            i.toolTip = tip
            menu.addItem(i)
        }
        func reset(_ d: Date) -> String { "↻ \(dateText(d)) · \(remainingText(d, now: now)) 남음" }

        // 헤더
        let src: String
        if let o = s.official {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            src = "claude.ai 공식 사용량 · \(f.string(from: o.fetchedAt)) 기준"
        } else {
            src = "이 Mac 로그 기준 추정"
        }
        line("Claude \(s.plan.isEmpty ? "" : s.plan + "  ")", size: 13, faint: src)
        if let e = s.officialError {
            line("⚠︎ \(e.message)", color: .systemOrange, size: 11)
        }
        menu.addItem(.separator())

        // 주간
        line(String(format: "주간 한도  %@%.0f%%", wTag, s.weeklyPct), faint: reset(s.weekReset))
        line("\(bar(s.weeklyPct)) \(String(format: "%.1f%%", s.weeklyPct))", color: color(s.weeklyPct), mono: true)
        if let o = s.official {
            var extras: [String] = []
            if let w = o.weeklyOpus { extras.append(String(format: "Opus %.0f%%", w.pct)) }
            if let w = o.weeklySonnet { extras.append(String(format: "Sonnet %.0f%%", w.pct)) }
            if !extras.isEmpty { line("  모델별 주간: " + extras.joined(separator: " · "), color: .secondaryLabelColor, size: 11) }
            if let h = o.fiveHour {
                let r = h.resetsAt.map { "↻ \(remainingText($0, now: now)) 남음" } ?? ""
                line(String(format: "  5시간 세션 %.0f%%", h.pct), color: color(h.pct), size: 11, faint: r)
            }
        } else {
            line("  이 Mac 로그 \(approxTokens(s.weekTokens)) / 약 \(approxTokens(Int(weeklyCapTokens))) 토큰",
                 color: .secondaryLabelColor, size: 11)
        }
        menu.addItem(.separator())

        // 월간
        line(String(format: "월간 한도  ~%.0f%%", s.monthPct), faint: reset(s.monthEnd))
        line("\(bar(s.monthPct)) \(String(format: "%.1f%%", s.monthPct))", color: color(s.monthPct), mono: true)
        let capNote = monthlyOverrideM > 0 ? "직접 지정" : "주간 한도 × \(Int((s.monthEnd.timeIntervalSince(s.monthStart) / 86400).rounded()))일/7"
        line("  이번 달 이 Mac \(approxTokens(s.monthTokens)) / 약 \(approxTokens(Int(s.monthCap))) 토큰 (\(capNote))",
             color: .secondaryLabelColor, size: 11,
             tip: "구독 플랜은 공식 월간 토큰 한도가 없습니다. 주간 한도를 이번 달 길이만큼 이어 붙인 값을 월 한도로 보고 계산합니다.")
        if let x = s.official?.extra, x.enabled {
            var t = "  추가 사용량(유료)"
            if let p = x.pct { t += String(format: " %.0f%%", p) }
            if let u = x.usedUSD, let l = x.limitUSD { t += String(format: "  $%.2f / $%.2f", u, l) }
            line(t, color: color(x.pct ?? 0), size: 11)
        }
        menu.addItem(.separator())

        // Top 3
        line("이번 주 토큰 많이 쓴 작업 Top 3 (이 Mac)", color: .secondaryLabelColor, size: 12)
        if s.top.isEmpty {
            line("  이번 주 Claude Code 사용 기록 없음", color: .secondaryLabelColor, size: 12)
        } else {
            let activeCut = now.addingTimeInterval(-30 * 60)
            for (i, t) in s.top.enumerated() {
                let live = t.last >= activeCut ? "●" : "○"
                let title = t.title.count > 34 ? String(t.title.prefix(33)) + "…" : t.title
                let share = s.weekTokens > 0 ? Double(t.tokens) / Double(s.weekTokens) * 100 : 0
                let cmd = t.cwd.isEmpty ? "claude --resume \(t.session)"
                    : "cd '\(t.cwd.replacingOccurrences(of: "'", with: "'\\''"))' && claude --resume \(t.session)"
                line("\(live) \(i + 1). \(title)",
                     faint: String(format: "%@ · %@ 토큰 · 이번 주 로컬의 %.0f%%", t.project, approxTokens(t.tokens), share),
                     action: #selector(copyResume(_:)), payload: cmd,
                     tip: "\(t.title)\n\n클릭: 이어서 하기 명령 복사\n\(cmd)")
            }
            line("  ● 최근 30분 내 활동 · 클릭하면 이어서 하기 명령 복사", color: .tertiaryLabelColor, size: 11)
        }
        menu.addItem(.separator())

        let st = NSMenuItem(title: "설정…", action: #selector(editSettings), keyEquivalent: ","); st.target = self; menu.addItem(st)
        let r = NSMenuItem(title: "새로고침", action: #selector(manualRefresh), keyEquivalent: "r"); r.target = self; menu.addItem(r)
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
    }

    @objc func copyResume(_ sender: NSMenuItem) {
        guard let cmd = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }

    @objc func editSettings() {
        let a = NSAlert()
        a.messageText = "설정"
        a.informativeText = "주간 % 와 리셋 시각은 claude.ai 계정에서 자동으로 가져옵니다.\n아래는 월간 계산과, 공식 값을 못 가져올 때의 추정용입니다."

        func row(_ label: String, _ value: String, _ placeholder: String) -> (NSView, NSTextField) {
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 0, y: 0, width: 170, height: 22)
            let f = NSTextField(frame: NSRect(x: 175, y: 0, width: 110, height: 22))
            f.stringValue = value
            f.placeholderString = placeholder
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
            v.addSubview(l); v.addSubview(f)
            return (v, f)
        }
        let (r1, day) = row("월 시작일 (결제일, 1–31)", "\(billingDay)", "1")
        let (r2, month) = row("월간 한도 M토큰 (비우면 자동)", monthlyOverrideM > 0 ? "\(monthlyOverrideM)" : "", "자동")
        let (r3, week) = row("주간 한도 M토큰 (추정용)", String(format: "%.3f", weeklyCapTokens / 1e6), "0.393")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 84))
        r1.frame.origin.y = 60; r2.frame.origin.y = 30; r3.frame.origin.y = 0
        box.addSubview(r1); box.addSubview(r2); box.addSubview(r3)
        a.accessoryView = box
        a.addButton(withTitle: "저장"); a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }

        if let d = Int(day.stringValue.trimmingCharacters(in: .whitespaces)), (1...31).contains(d) { billingDay = d }
        let m = month.stringValue.trimmingCharacters(in: .whitespaces)
        if m.isEmpty { monthlyOverrideM = 0 } else if let x = Double(m), x > 0 { monthlyOverrideM = x }
        if let x = Double(week.stringValue.trimmingCharacters(in: .whitespaces)), x > 0 { weeklyCapTokens = x * 1e6 }
        refresh(force: false)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()

// 사용량 계산 로직 (Foundation만 사용 — UI와 분리)
import Foundation

// MARK: - 날짜

/// "2026-12-13T11:10:25.240Z", "2026-12-17T03:59:59.943679+00:00" 같은 ISO-8601을 모두 파싱.
/// (ISO8601DateFormatter는 소수점 6자리를 못 읽는 경우가 있어서 소수점을 잘라낸 뒤 파싱합니다.)
private let isoNoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

func parseISO(_ s: String?) -> Date? {
    guard var s = s, !s.isEmpty else { return nil }
    if let r = s.range(of: "\\.[0-9]+", options: .regularExpression) { s.removeSubrange(r) }
    return isoNoFrac.date(from: s)
}

// MARK: - 설정 폴더

func claudeConfigDirs() -> [URL] {
    if let env = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !env.isEmpty {
        return env.split(separator: ",").map { URL(fileURLWithPath: String($0).trimmingCharacters(in: .whitespaces)) }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [home.appendingPathComponent(".claude"), home.appendingPathComponent(".config/claude")]
}

// MARK: - 공식 사용량 (claude.ai 계정의 실제 한도 %)

struct LimitWindow { let pct: Double; let resetsAt: Date? }

struct ExtraUsage {
    let enabled: Bool
    let pct: Double?
    let usedUSD: Double?
    let limitUSD: Double?
}

struct Official {
    var fiveHour: LimitWindow?
    var weekly: LimitWindow?
    var weeklyOpus: LimitWindow?
    var weeklySonnet: LimitWindow?
    var extra: ExtraUsage?
    var fetchedAt: Date
}

struct Credentials {
    let token: String
    let expiresAt: Date?
    let plan: String
}

enum OfficialError: Error {
    case noCredentials, expired, unauthorized, rateLimited, http(Int), network(String), parse

    var message: String {
        switch self {
        case .noCredentials: return "Claude Code 로그인 정보를 못 찾음 (터미널에서 claude 로그인 필요)"
        case .expired: return "로그인 토큰 만료 — 터미널에서 claude 를 한 번 실행하면 갱신됩니다"
        case .unauthorized: return "인증 실패(401) — 터미널에서 claude 를 한 번 실행해 주세요"
        case .rateLimited: return "요청이 많아 잠시 제한됨(429) — 몇 분 뒤 자동 재시도"
        case .http(let c): return "서버 응답 오류 HTTP \(c)"
        case .network(let m): return "네트워크 오류: \(m)"
        case .parse: return "응답 형식을 읽지 못함"
        }
    }
}

/// "max" + "default_claude_max_5x" → "Max 5x"
func planName(subscription: String?, tier: String?) -> String {
    let t = (tier ?? "").lowercased()
    if t.contains("20x") { return "Max 20x" }
    if t.contains("5x") { return "Max 5x" }
    switch (subscription ?? "").lowercased() {
    case "max": return "Max"
    case "pro": return "Pro"
    case "team": return "Team"
    case "enterprise": return "Enterprise"
    case "": return "플랜 정보 없음"
    case let s: return s.prefix(1).uppercased() + String(s.dropFirst())
    }
}

func parseCredentials(_ data: Data) -> Credentials? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let o = obj["claudeAiOauth"] as? [String: Any],
          let token = o["accessToken"] as? String, !token.isEmpty else { return nil }
    var exp: Date? = nil
    if let ms = (o["expiresAt"] as? NSNumber)?.doubleValue { exp = Date(timeIntervalSince1970: ms / 1000) }
    return Credentials(token: token, expiresAt: exp,
                       plan: planName(subscription: o["subscriptionType"] as? String, tier: o["rateLimitTier"] as? String))
}

/// Claude Code가 저장한 OAuth 로그인 정보. macOS는 키체인, 그 외에는 ~/.claude/.credentials.json.
/// 키체인 접근 시 macOS가 한 번 허용 여부를 묻습니다 → "항상 허용".
func readCredentials() -> Credentials? {
    #if os(macOS)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil {
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0 {
            let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let c = parseCredentials(Data(trimmed.utf8)) { return c }
        }
    }
    #endif
    for dir in claudeConfigDirs() {
        if let d = try? Data(contentsOf: dir.appendingPathComponent(".credentials.json")),
           let c = parseCredentials(d) { return c }
    }
    return nil
}

private func limitWindow(_ any: Any?) -> LimitWindow? {
    guard let d = any as? [String: Any], let u = (d["utilization"] as? NSNumber)?.doubleValue else { return nil }
    return LimitWindow(pct: u, resetsAt: parseISO(d["resets_at"] as? String))
}

func parseOfficial(_ data: Data, now: Date) -> Official? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var r = Official(fetchedAt: now)
    r.fiveHour = limitWindow(o["five_hour"])
    r.weekly = limitWindow(o["seven_day"])
    r.weeklyOpus = limitWindow(o["seven_day_opus"])
    r.weeklySonnet = limitWindow(o["seven_day_sonnet"])
    if let e = o["extra_usage"] as? [String: Any] {
        // monthly_limit / used_credits 는 센트 단위
        let lim = (e["monthly_limit"] as? NSNumber)?.doubleValue
        let used = (e["used_credits"] as? NSNumber)?.doubleValue
        r.extra = ExtraUsage(enabled: (e["is_enabled"] as? Bool) ?? false,
                             pct: (e["utilization"] as? NSNumber)?.doubleValue,
                             usedUSD: used.map { $0 / 100 }, limitUSD: lim.map { $0 / 100 })
    }
    if r.fiveHour == nil && r.weekly == nil { return nil }
    return r
}

/// claude.ai 설정 > 사용량 화면과 같은 값을 주는 엔드포인트 (Claude Code의 /usage 가 쓰는 것과 동일).
func fetchOfficial(_ c: Credentials, now: Date = Date()) -> Result<Official, OfficialError> {
    if let exp = c.expiresAt, exp < now { return .failure(.expired) }
    var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
    req.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue("claude-usage-menubar", forHTTPHeaderField: "User-Agent")
    req.timeoutInterval = 15

    let sem = DispatchSemaphore(value: 0)
    var result: Result<Official, OfficialError> = .failure(.network("응답 없음"))
    URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if let err = err { result = .failure(.network(err.localizedDescription)); return }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200:
            if let d = data, let o = parseOfficial(d, now: now) { result = .success(o) } else { result = .failure(.parse) }
        case 401, 403: result = .failure(.unauthorized)
        case 429: result = .failure(.rateLimited)
        default: result = .failure(.http(code))
        }
    }.resume()
    _ = sem.wait(timeout: .now() + 20)
    return result
}

// MARK: - 로컬 로그 (~/.claude/projects/**/*.jsonl)

struct UsageRecord {
    let date: Date
    let tokens: Int      // input + output + cache_creation (cache_read 제외)
    let session: String
    let key: String      // 중복 제거용 messageId|requestId
}

struct SessionMeta {
    var customTitle = ""   // /rename 등으로 직접 붙인 제목
    var aiTitle = ""       // Claude Code가 자동으로 붙인 제목
    var promptTitle = ""   // 첫 요청 문장
    var cwd = ""

    var title: String {
        if !customTitle.isEmpty { return customTitle }
        if !aiTitle.isEmpty { return aiTitle }
        return promptTitle
    }

    mutating func merge(_ o: SessionMeta) {
        if customTitle.isEmpty { customTitle = o.customTitle }
        if aiTitle.isEmpty { aiTitle = o.aiTitle }
        if promptTitle.isEmpty { promptTitle = o.promptTitle }
        if cwd.isEmpty { cwd = o.cwd }
    }
}

/// 파일 하나를 읽은 결과. jsonl은 뒤에 덧붙기만 하므로 offset 이후만 이어서 읽습니다.
struct FileScan {
    var offset: UInt64 = 0
    var records: [UsageRecord] = []
    var meta: [String: SessionMeta] = [:]
}

private func decodeEntities(_ s: String) -> String {
    s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
     .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
     .replacingOccurrences(of: "&amp;", with: "&")
}

private func inner(_ s: String, open: String, close: String) -> String? {
    guard let a = s.range(of: open) else { return nil }
    var from = a.upperBound
    if open.hasSuffix(" ") || !open.hasSuffix(">") {          // "<message ..." 처럼 속성이 있는 태그
        guard let gt = s.range(of: ">", range: from..<s.endIndex) else { return nil }
        from = gt.upperBound
    }
    guard let b = s.range(of: close, range: from..<s.endIndex) else { return nil }
    return String(s[from..<b.lowerBound])
}

/// 자동 제목 중 의미 없는 기본값
private func isGenericTitle(_ t: String) -> Bool {
    let l = t.lowercased()
    return l.hasPrefix("local session") || l.hasPrefix("remote session") || l.hasPrefix("new session") || l == "untitled"
}

/// 사용자 메시지에서 작업 제목으로 쓸 한 줄을 뽑음.
/// 원격/중계 세션은 <relay><note>…</note> 나 <wake><message>…</message> 안에 실제 요청이 들어 있습니다.
func promptTitle(_ message: [String: Any]) -> String? {
    var text: String? = nil
    if let s = message["content"] as? String {
        text = s
    } else if let arr = message["content"] as? [[String: Any]] {
        text = arr.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String
    }
    guard var t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    if t.hasPrefix("<") {
        if let n = inner(t, open: "<note>", close: "</note>") { t = n }
        else if let m = inner(t, open: "<message ", close: "</message>") { t = m }
        else { return nil }   // 명령어 출력, 시스템 알림 등
    }
    t = decodeEntities(t.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression))
    for raw in t.split(whereSeparator: \.isNewline) {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if let r = line.range(of: "Task:") { line = line[r.upperBound...].trimmingCharacters(in: .whitespaces) }
        if line.count >= 2 { return line }
    }
    return nil
}

private let typeUser = Data("\"type\":\"user\"".utf8)
private let typeTitle = Data("-title\"".utf8)
private let usageKey = Data("\"usage\"".utf8)

/// jsonl 데이터(완성된 줄들)를 읽어 scan 에 추가.
func scanLines(_ data: Data, into scan: inout FileScan, fallbackSession: String) {
    var lineStart = data.startIndex
    while lineStart < data.endIndex {
        let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
        let line = data[lineStart..<lineEnd]
        lineStart = lineEnd < data.endIndex ? lineEnd + 1 : data.endIndex
        if line.isEmpty { continue }

        let hasUsage = line.range(of: usageKey) != nil
        let isTitle = !hasUsage && line.range(of: typeTitle) != nil
        let isUser = !hasUsage && !isTitle && line.range(of: typeUser) != nil
        guard hasUsage || isTitle || isUser else { continue }
        // 이미 제목을 찾은 세션의 사용자 메시지(대부분 큰 tool_result)는 건너뜀
        if isUser, let m = scan.meta[sessionIdPrefix(line) ?? fallbackSession],
           !m.promptTitle.isEmpty, !m.cwd.isEmpty { continue }

        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
        let session = (obj["sessionId"] as? String) ?? fallbackSession
        let type = obj["type"] as? String ?? ""
        var meta = scan.meta[session] ?? SessionMeta()

        if meta.cwd.isEmpty, let cwd = obj["cwd"] as? String { meta.cwd = cwd }
        if type == "custom-title", let t = obj["customTitle"] as? String, !t.isEmpty {
            meta.customTitle = t
        } else if type == "ai-title", let t = obj["aiTitle"] as? String, !t.isEmpty, !isGenericTitle(t) {
            meta.aiTitle = t
        } else if type == "user", meta.promptTitle.isEmpty, (obj["isSidechain"] as? Bool) != true,
                  let msg = obj["message"] as? [String: Any], let t = promptTitle(msg) {
            meta.promptTitle = t
        }
        scan.meta[session] = meta

        guard type == "assistant", hasUsage,
              let msg = obj["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any],
              let date = parseISO(obj["timestamp"] as? String) else { continue }
        func n(_ k: String) -> Int { (usage[k] as? NSNumber)?.intValue ?? 0 }
        let tokens = n("input_tokens") + n("output_tokens") + n("cache_creation_input_tokens")
        let key = "\(msg["id"] as? String ?? "")|\(obj["requestId"] as? String ?? "")"
        scan.records.append(UsageRecord(date: date, tokens: tokens, session: session, key: key))
    }
}

/// 줄 안의 "sessionId":"…" 값을 JSON 파싱 없이 꺼냄 (건너뛸지 판단용).
private let sessionKey = Data("\"sessionId\":\"".utf8)
private func sessionIdPrefix(_ line: Data) -> String? {
    guard let r = line.range(of: sessionKey) else { return nil }
    let from = r.upperBound
    guard let q = line[from...].firstIndex(of: 0x22) else { return nil }
    return String(decoding: line[from..<q], as: UTF8.self)
}

/// 파일별 캐시: 처음엔 전체를, 이후엔 새로 덧붙은 부분만 읽음.
final class LogStore {
    private var cache: [String: FileScan] = [:]

    func load(since: Date) -> (records: [UsageRecord], meta: [String: SessionMeta]) {
        let fm = FileManager.default
        var seenPaths = Set<String>()
        for dir in claudeConfigDirs() {
            let root = dir.appendingPathComponent("projects")
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            for case let url as URL in en where url.pathExtension == "jsonl" {
                let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if (rv?.contentModificationDate ?? .distantPast) < since { continue }
                let size = UInt64(rv?.fileSize ?? 0)
                let path = url.path
                seenPaths.insert(path)
                var scan = cache[path] ?? FileScan()
                if size < scan.offset { scan = FileScan() }          // 파일이 새로 쓰였으면 처음부터
                if size == scan.offset { cache[path] = scan; continue }
                guard let fh = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? fh.close() }
                do { try fh.seek(toOffset: scan.offset) } catch { continue }
                let chunk = fh.readDataToEndOfFile()
                // 마지막 줄이 아직 쓰이는 중일 수 있으니 완성된 줄까지만 처리
                guard let lastNL = chunk.lastIndex(of: 0x0A) else { cache[path] = scan; continue }
                let complete = chunk[chunk.startIndex...lastNL]
                // 서브에이전트 로그(<세션>/subagents/agent-*.jsonl)는 부모 세션으로 합산
                var fallback = url.deletingPathExtension().lastPathComponent
                if url.deletingLastPathComponent().lastPathComponent == "subagents" {
                    fallback = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                }
                scanLines(complete, into: &scan, fallbackSession: fallback)
                scan.offset += UInt64(complete.count)
                cache[path] = scan
            }
        }
        cache = cache.filter { seenPaths.contains($0.key) }

        var keys = Set<String>()
        var records: [UsageRecord] = []
        var meta: [String: SessionMeta] = [:]
        for scan in cache.values {
            for r in scan.records where r.date >= since {
                if r.key != "|" {
                    if keys.contains(r.key) { continue }
                    keys.insert(r.key)
                }
                records.append(r)
            }
            for (s, m) in scan.meta { meta[s, default: SessionMeta()].merge(m) }
        }
        return (records, meta)
    }
}

// MARK: - 기간 계산

/// 월 시작일(billingDay) 기준 이번 달 구간. 31일처럼 없는 날은 그 달 말일로.
func monthWindow(now: Date, billingDay: Int, cal: Calendar = .current) -> (start: Date, end: Date) {
    func anchor(_ base: Date) -> Date {
        let ym = cal.dateComponents([.year, .month], from: base)
        let first = cal.date(from: ym) ?? base
        let days = cal.range(of: .day, in: .month, for: first)?.count ?? 28
        var c = ym
        c.day = min(max(1, billingDay), days)
        return cal.date(from: c) ?? first
    }
    var start = anchor(now)
    if start > now { start = anchor(cal.date(byAdding: .month, value: -1, to: now) ?? now) }
    let end = anchor(cal.date(byAdding: .month, value: 1, to: start) ?? now)
    return (start, end)
}

/// 공식 리셋 시각이 없을 때: 마지막으로 알았던 리셋 시각을 7일씩 앞으로 굴림. 그것도 없으면 월요일 11:00.
func fallbackWeeklyReset(now: Date, lastKnown: Date?, cal: Calendar = .current) -> Date {
    if var r = lastKnown {
        while r <= now { r = r.addingTimeInterval(7 * 86400) }
        while r.addingTimeInterval(-7 * 86400) > now { r = r.addingTimeInterval(-7 * 86400) }
        return r
    }
    return cal.nextDate(after: now, matching: DateComponents(hour: 11, minute: 0, weekday: 2),
                        matchingPolicy: .nextTime) ?? now.addingTimeInterval(7 * 86400)
}

/// "3일 4시간" / "5시간 12분" / "12분"
func remainingText(_ d: Date, now: Date) -> String {
    let secs = max(0, Int(d.timeIntervalSince(now)))
    let days = secs / 86400, hours = (secs % 86400) / 3600, mins = (secs % 3600) / 60
    if days > 0 { return "\(days)일 \(hours)시간" }
    if hours > 0 { return "\(hours)시간 \(mins)분" }
    return "\(mins)분"
}

func approxTokens(_ n: Int) -> String {
    switch n {
    case 1_000_000...: return String(format: "%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "%.0fK", Double(n) / 1e3)
    default: return "\(n)"
    }
}

// MARK: - 작업별 집계

struct TaskUsage {
    let session: String
    let title: String
    let project: String
    let cwd: String
    let tokens: Int
    let last: Date
}

func topTasks(_ records: [UsageRecord], meta: [String: SessionMeta], since: Date, limit: Int = 3) -> [TaskUsage] {
    var acc: [String: (tokens: Int, last: Date)] = [:]
    for r in records where r.date >= since {
        var a = acc[r.session] ?? (tokens: 0, last: Date.distantPast)
        a.tokens += r.tokens
        if r.date > a.last { a.last = r.date }
        acc[r.session] = a
    }
    return acc.filter { $0.value.tokens > 0 }
        .sorted { $0.value.tokens > $1.value.tokens }
        .prefix(limit)
        .map { kv in
            let m = meta[kv.key] ?? SessionMeta()
            let project = m.cwd.isEmpty ? "unknown" : URL(fileURLWithPath: m.cwd).lastPathComponent
            let title = m.title.isEmpty ? "(제목 없음 \(kv.key.prefix(8)))" : m.title
            return TaskUsage(session: kv.key, title: title, project: project, cwd: m.cwd, tokens: kv.value.tokens, last: kv.value.last)
        }
}

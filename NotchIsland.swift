// NotchIsland (ai-usage-notch) — 맥북 노치에서 AI 사용량을 보는 위젯
// 단계: 닫힘(노치 크기) → 미니멀(마우스 올림) → 풀(클릭)
// 위젯: AI 사용량(Claude·Codex·Antigravity 외), 시계, 앱 바로가기, 음악(데모) — ⚙에서 켜고 끄고 순서 변경
// 빌드: ./build.sh (설치까지) · ./build.sh release (배포용 zip만)
// 라이선스: MIT
// 로그: ~/Library/Logs/NotchIsland.log (토큰은 절대 기록하지 않음)

import AppKit
import SwiftUI
import ServiceManagement
import Security
import UniformTypeIdentifiers
import ScriptingBridge

// MARK: - 로그

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/NotchIsland.log")
    static func write(_ s: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(s)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - AI 사용량 데이터

struct UsageWindow: Codable, Equatable {
    var usedPercent: Double      // 0~100
    var resetsAt: Date?
}

struct AIUsage: Codable, Equatable {
    var service: String
    var plan: String?
    var fiveHour: UsageWindow?
    var weekly: UsageWindow?
    var daily: UsageWindow?      // Gemini는 5시간/주간 대신 일일 한도
    var modelWeekly: UsageWindow?    // 모델별 주간 한도 (Claude Max 이상의 Fable 한도)
    var modelWeeklyName: String?     // 그 모델 이름 (예: "Fable")
    var updatedAt: Date?         // 이 숫자가 기록된 시각
    var error: String?
    var balance: String?         // 크레딧/잔액형 서비스 (예: "$12.30")
    var balanceLabel: String?    // "잔액", "사용" 등
    var needsConnect: Bool?      // 사용자가 "연결하기"를 눌러야 함

    var hasData: Bool { fiveHour != nil || weekly != nil || daily != nil || balance != nil }
}

// MARK: - AI 서비스 목록

enum ServiceKind { case local, apiKey }

struct ServiceInfo: Identifiable {
    let id: String
    let name: String
    let kind: ServiceKind
    let note: String       // 설정 화면 설명
}

let serviceCatalog: [ServiceInfo] = [
    .init(id: "Claude",      name: "Claude",      kind: .local,  note: "Claude Code 로그인으로 5시간·주간 한도, Max 이상은 Fable 한도 (키체인 허용 1번)"),
    .init(id: "ChatGPT",     name: "Codex",       kind: .local,  note: "Codex 사용 기록에서 5시간·주간 한도 · ChatGPT 채팅 한도는 안 보임 (허용 창 없음)"),
    .init(id: "Gemini",      name: "Antigravity", kind: .local,  note: "Antigravity가 켜져 있을 때 5시간·주간 한도 · Gemini 앱 채팅 한도는 안 보임 (허용 창 없음)"),
    .init(id: "DeepSeek",    name: "DeepSeek",    kind: .apiKey, note: "API 잔액 · platform.deepseek.com 에서 API 키 발급"),
    .init(id: "OpenRouter",  name: "OpenRouter",  kind: .apiKey, note: "API 크레딧 · openrouter.ai/settings/keys"),
    .init(id: "Kimi",        name: "Kimi",        kind: .apiKey, note: "Moonshot API 잔액 · platform.moonshot.ai"),
    .init(id: "SiliconFlow", name: "SiliconFlow", kind: .apiKey, note: "API 잔액 · cloud.siliconflow.cn"),
]

/// 사용자가 직접 추가하는 서비스: 조회 주소 + 헤더 + 값 위치(JSON 경로)
struct CustomService: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var url = ""
    var headerName = "Authorization"
    var headerValue = "Bearer "
    var valuePath = ""        // 예: data.balance
    var limitPath = ""        // 비우면 값만 표시, 채우면 값/한도로 % 막대
    var prefix = ""           // 예: "$"
    var serviceID: String { "custom:" + id }
}

/// "data.items.0.balance" 같은 경로로 JSON 값 꺼내기
func valueAt(_ path: String, in any: Any?) -> Any? {
    var cur = any
    for part in path.split(separator: ".").map(String.init) where !part.isEmpty {
        if let d = cur as? [String: Any] { cur = d[part] }
        else if let a = cur as? [Any], let i = Int(part), a.indices.contains(i) { cur = a[i] }
        else { return nil }
    }
    return cur
}

func money(_ v: Double, _ prefix: String) -> String {
    prefix + (abs(v) >= 100 ? String(format: "%.0f", v) : String(format: "%.2f", v))
}

func parseISO(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

func num(_ any: Any?) -> Double? {
    if let d = any as? Double { return d }
    if let i = any as? Int { return Double(i) }
    if let s = any as? String { return Double(s) }
    return nil
}

/// JSON 안 어디에 있든 key를 찾아준다
func findKey(_ key: String, in any: Any) -> Any? {
    if let d = any as? [String: Any] {
        if let v = d[key] { return v }
        for v in d.values { if let r = findKey(key, in: v) { return r } }
    } else if let a = any as? [Any] {
        for v in a { if let r = findKey(key, in: v) { return r } }
    }
    return nil
}

// MARK: Claude — Claude Code 로그인 정보(키체인)로 사용량 조회

enum ClaudeProvider {
    // 앱이 키체인을 직접 읽으면, 빌드할 때마다 서명이 바뀌어서 "허용?" 창이 매번 뜬다.
    // 대신 애플의 /usr/bin/security 도구로 읽는다 — Claude Code도 이 도구를 써서 보통 창이 안 뜨고,
    // 떠도 한 번 "항상 허용"하면 다시 빌드해도 유지된다.
    static func readKeychain(service: String) -> Data? {
        if debugStage != nil { return nil }            // 디버그 실행은 키체인을 건드리지 않음
        Log.write("claude keychain read")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { Log.write("claude security run error"); return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { Log.write("claude security exit \(p.terminationStatus)"); return nil }
        return data
    }

    /// 내부 이름 → 화면 이름. 2026-10-30부터 Max 5x는 "Max", Max 20x는 "Ultra"로 이름이 바뀜
    static func planName(_ raw: String) -> String? {
        let s = raw.lowercased()
        if s.contains("ultra") || (s.contains("max") && s.contains("20x")) { return "Ultra" }
        if s.contains("max") { return "Max" }
        if s.contains("pro") { return "Pro" }
        if s.contains("team") { return "Team" }
        if s.contains("enterprise") { return "Enterprise" }
        if s.contains("free") { return "Free" }
        return nil
    }

    static func prettyPlan(sub: String?, tier: String?) -> String? {
        guard let sub else { return nil }
        return planName(sub + " " + (tier ?? "")) ?? (sub.prefix(1).uppercased() + sub.dropFirst())
    }

    // 키체인은 매번 읽지 않고 메모리에 기억해둔다 (자꾸 "허용?" 창이 뜨는 것 방지)
    struct Cred { let token: String; let expires: Date?; let plan: String? }
    static var cred: Cred?
    static var keychainBlocked = false     // 거부되면 자동으로는 다시 묻지 않음 (새로고침 버튼으로만)

    static func loadCred(manual: Bool) -> Cred? {
        if let c = cred, (c.expires ?? .distantFuture) > Date() { return c }
        if keychainBlocked && !manual { return nil }
        guard let data = readKeychain(service: "Claude Code-credentials"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String else {
            keychainBlocked = true
            return nil
        }
        keychainBlocked = false
        let exp = num(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        cred = Cred(token: token, expires: exp,
                    plan: prettyPlan(sub: oauth["subscriptionType"] as? String, tier: oauth["rateLimitTier"] as? String))
        return cred
    }

    // 토큰은 Claude Code CLI를 실행할 때만 갱신된다. 데스크톱 앱만 쓰면 만료된 채 남으므로,
    // 만료 직전에 CLI로 아주 짧은 질문(Haiku, "ok")을 보내서 CLI가 스스로 갱신·저장하게 한다. (20분에 최대 1번)
    static var lastCLIRefresh = Date.distantPast
    static var backoffUntil = Date.distantPast
    static var backoffSeconds: Double = 0
    static var serverPlan: String?
    static var profileFetchedAt = Date.distantPast

    /// 서버 계정 정보에서 요금제 이름 (예: "Max", "Ultra"). 실패하면 nil → Claude Code에 저장된 값 사용
    static func fetchPlan(token: String) async -> String? {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 10
        guard let (d, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let j = try? JSONSerialization.jsonObject(with: d) else {
            Log.write("claude profile HTTP \(code)"); return nil
        }
        let tier = findKey("rate_limit_tier", in: j) as? String
        let type = findKey("organization_type", in: j) as? String
        let hasMax = findKey("has_claude_max", in: j) as? Bool
        let hasPro = findKey("has_claude_pro", in: j) as? Bool
        // 이메일·이름은 기록하지 않고 요금제 관련 값만 기록
        Log.write("claude profile HTTP 200 tier=\(tier ?? "-") type=\(type ?? "-") max=\(hasMax.map(String.init) ?? "-") pro=\(hasPro.map(String.init) ?? "-")")
        for raw in [tier, type].compactMap({ $0 }) {
            if let name = planName(raw) { return name }
        }
        if hasMax == true { return "Max" }
        if hasPro == true { return "Pro" }
        return nil
    }

    static func refreshViaCLI() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.local/bin/claude", home + "/.claude/local/claude"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            Log.write("claude cli not found"); return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-p", "--model", "haiku", "reply with: ok"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory     // 프로젝트 설정을 안 읽게
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run() } catch { Log.write("claude cli run error"); return false }
        let deadline = Date().addingTimeInterval(90)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if p.isRunning { p.terminate(); Log.write("claude cli timeout"); return false }
        Log.write("claude cli refresh exit \(p.terminationStatus)")
        return p.terminationStatus == 0
    }

    static func fetch(manual: Bool = false) async -> AIUsage {
        var u = AIUsage(service: "Claude")
        var loaded = loadCred(manual: manual)
        if let c = loaded, let exp = c.expires, exp < Date().addingTimeInterval(180),
           manual || Date().timeIntervalSince(lastCLIRefresh) > 1200 {
            lastCLIRefresh = Date()
            if refreshViaCLI() { cred = nil; loaded = loadCred(manual: true) }
        }
        guard let c = loaded else {
            u.error = keychainBlocked ? "키체인 거부됨 · 새로고침으로 다시 시도" : "토큰 만료 · Claude Code 한 번 실행"
            return u
        }
        let token = c.token
        u.plan = serverPlan ?? c.plan
        if let exp = c.expires, exp < Date() {
            cred = nil
            u.error = "토큰 만료 · Claude Code 한 번 실행"; return u
        }
        // 서버가 "너무 자주 묻는다"(429)고 했으면 정한 시간까지 쉬기 (새로고침 버튼은 예외)
        if Date() < backoffUntil {          // 새로고침 버튼도 서버 제한은 지킴
            u.error = "서버 제한 · \(max(Int(backoffUntil.timeIntervalSinceNow / 60), 1))분 뒤 다시"
            return u
        }

        // 요금제는 서버의 계정 정보에서 확인 (Claude Code에 저장된 값은 업그레이드해도 안 바뀔 수 있음)
        if manual || Date().timeIntervalSince(profileFetchedAt) > 1800 {
            profileFetchedAt = Date()
            if let p = await fetchPlan(token: token) { serverPlan = p; u.plan = p }
        }

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 10
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            let body = (String(data: d.prefix(600), encoding: .utf8) ?? "").replacingOccurrences(of: "\n", with: " ")
            Log.write("claude HTTP \(code) \(body)")
            if code == 401 { cred = nil }      // 토큰이 바뀌었으면 다음번에 다시 읽기
            if code == 429 {
                // 서버가 알려준 대기 시간이 있으면 따르고, 없으면 2분 → 4분 → 8분 … 최대 15분
                let retryAfter = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
                backoffSeconds = max(retryAfter, backoffSeconds == 0 ? 120 : min(backoffSeconds * 2, 900))
                backoffUntil = Date().addingTimeInterval(backoffSeconds)
                Log.write("claude backoff \(Int(backoffSeconds))s (Retry-After: \(Int(retryAfter)))")
                u.error = "서버 제한 · \(Int(backoffSeconds / 60))분 뒤 다시"; return u
            }
            guard code == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                u.error = "응답 오류 \(code)"; return u
            }
            backoffSeconds = 0
            func window(_ any: Any?) -> UsageWindow? {
                guard let o = any as? [String: Any], let p = num(o["utilization"]) else { return nil }
                return UsageWindow(usedPercent: p, resetsAt: parseISO(o["resets_at"] as? String))
            }
            u.fiveHour = window(j["five_hour"])
            u.weekly = window(j["seven_day"])
            // 모델별 주간 한도: limits 목록에서 kind가 "weekly_scoped"이고 모델이 지정된 항목 (Fable 우선)
            // Max 이상 요금제에만 있음. Pro/Free는 표시하지 않는다.
            if !["Pro", "Free"].contains(u.plan ?? ""), let limits = j["limits"] as? [[String: Any]] {
                let scoped = limits.compactMap { l -> (String, UsageWindow)? in
                    guard l["kind"] as? String == "weekly_scoped",
                          let scope = l["scope"] as? [String: Any],
                          let m = scope["model"] as? [String: Any],
                          let name = m["display_name"] as? String,
                          let p = num(l["percent_precise"]) ?? num(l["percent"]) else { return nil }
                    return (name, UsageWindow(usedPercent: p, resetsAt: parseISO(l["resets_at"] as? String)))
                }
                if let pick = scoped.first(where: { $0.0.lowercased().contains("fable") }) ?? scoped.first {
                    u.modelWeeklyName = pick.0; u.modelWeekly = pick.1
                }
            }
            u.updatedAt = Date()
        } catch {
            u.error = "네트워크 오류"; Log.write("claude error \(error.localizedDescription)")
        }
        return u
    }
}

// MARK: ChatGPT — Codex가 남긴 세션 기록(~/.codex/sessions)에서 마지막 한도 값 읽기

enum CodexProvider {
    static func recentFiles(limit: Int) -> [URL] {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        func subdirs(_ u: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.hasDirectoryPath }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        }
        var files: [URL] = []
        outer: for y in subdirs(root) { for m in subdirs(y) { for d in subdirs(m) {
            let js = ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "jsonl" }
            files += js
            if files.count >= limit { break outer }
        }}}
        func mtime(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return files.sorted { mtime($0) > mtime($1) }
    }

    static func tail(_ url: URL, bytes: Int = 1_000_000) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        guard let d = try? h.readToEnd() else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    static func fetch() -> AIUsage {
        var u = AIUsage(service: "ChatGPT")
        for file in recentFiles(limit: 12) {
            guard let text = tail(file) else { continue }
            for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                      let rl = findKey("rate_limits", in: obj) as? [String: Any] else { continue }
                let stamp = parseISO((obj as? [String: Any])?["timestamp"] as? String) ?? Date()
                if let p = rl["plan_type"] as? String { u.plan = p.prefix(1).uppercased() + p.dropFirst() }
                for key in ["primary", "secondary"] {
                    guard let w = rl[key] as? [String: Any], let pct = num(w["used_percent"]) else { continue }
                    var reset: Date?
                    if let r = num(w["resets_at"]) { reset = Date(timeIntervalSince1970: r) }
                    else if let r = num(w["resets_in_seconds"]) { reset = stamp.addingTimeInterval(r) }
                    let win = UsageWindow(usedPercent: pct, resetsAt: reset)
                    let minutes = num(w["window_minutes"]) ?? (key == "primary" ? 300 : 10080)
                    if minutes <= 600 { u.fiveHour = win } else { u.weekly = win }
                }
                u.updatedAt = stamp
                return u
            }
        }
        u.error = "Codex 사용 기록 없음"
        return u
    }
}

// MARK: Gemini — 실행 중인 Antigravity 앱의 내부 서버(127.0.0.1)에 물어보기
// Antigravity가 ~/.gemini/antigravity/daemon/hub_<포트>.json 에 포트와 접속 키를 적어둔다

enum AntigravityProvider {
    static var cachedPlan: String?
    static var planFetchedAt = Date.distantPast

    static func hubInfo() -> [String: Any]? {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/daemon")
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
        for f in files.sorted(by: { ($0.mtime) > ($1.mtime) }) {
            guard let d = try? Data(contentsOf: f),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let pid = num(j["pid"]), kill(pid_t(pid), 0) == 0 else { continue }   // 살아있는 프로세스만
            return j
        }
        return nil
    }

    static func call(_ method: String, hub: [String: Any]) async throws -> (Int, [String: Any]) {
        guard let port = num(hub["httpPort"]), let csrf = hub["csrfToken"] as? String else { return (0, [:]) }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(Int(port))/exa.language_server_pb.LanguageServerService/\(method)")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(csrf, forHTTPHeaderField: "x-codeium-csrf-token")
        req.httpBody = Data("{}".utf8)
        req.timeoutInterval = 6
        let (d, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (code, (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:])
    }

    static func fetch() async -> AIUsage {
        var u = AIUsage(service: "Gemini")
        u.plan = cachedPlan
        guard let hub = hubInfo() else { u.error = "Antigravity 꺼짐"; return u }
        do {
            // 요금제 이름은 자주 안 바뀌니 10분에 한 번만
            if cachedPlan == nil || Date().timeIntervalSince(planFetchedAt) > 600 {
                let (c, s) = try await call("GetUserStatus", hub: hub)
                if c == 200, let plan = findKey("planName", in: s) as? String {
                    cachedPlan = plan; planFetchedAt = Date(); u.plan = plan
                }
            }
            let (code, q) = try await call("RetrieveUserQuotaSummary", hub: hub)
            guard code == 200,
                  let groups = (q["response"] as? [String: Any])?["groups"] as? [[String: Any]], !groups.isEmpty else {
                Log.write("antigravity quota HTTP \(code)")
                u.error = "응답 오류 \(code)"; return u
            }
            // "Gemini Models" 묶음 (없으면 첫 번째 묶음)
            let g = groups.first { ($0["displayName"] as? String ?? "").localizedCaseInsensitiveContains("gemini") } ?? groups[0]
            for b in (g["buckets"] as? [[String: Any]]) ?? [] {
                guard let rem = num(b["remainingFraction"]) else { continue }
                let w = UsageWindow(usedPercent: (1 - rem) * 100, resetsAt: parseISO(b["resetTime"] as? String))
                switch b["window"] as? String {
                case "5h":     u.fiveHour = w
                case "weekly": u.weekly = w
                default: break
                }
            }
            u.updatedAt = Date()
        } catch {
            u.error = "Antigravity 응답 없음"; Log.write("antigravity error \(error.localizedDescription)")
        }
        return u
    }
}

extension URL {
    var mtime: Date {
        (try? resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

// MARK: API 키로 조회하는 서비스 (허용 창 없음 — 사용자가 키를 붙여넣음)

enum KeyProvider {
    static func get(_ url: String, headers: [String: String]) async -> (Int, Any?) {
        guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)) else { return (0, nil) }
        var req = URLRequest(url: u)
        for (k, v) in headers where !k.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        req.timeoutInterval = 10
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (code, try? JSONSerialization.jsonObject(with: d))
        } catch { return (-1, nil) }
    }

    static func fetch(id: String, key: String) async -> AIUsage {
        var u = AIUsage(service: id)
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { u.error = "설정에서 API 키를 넣어줘"; return u }
        let auth = ["Authorization": "Bearer \(k)"]
        u.balanceLabel = "잔액"

        switch id {
        case "DeepSeek":
            let (c, j) = await get("https://api.deepseek.com/user/balance", headers: auth)
            guard c == 200, let infos = valueAt("balance_infos", in: j) as? [[String: Any]], let b = infos.first else {
                u.error = errorText(c); return u
            }
            let cur = (b["currency"] as? String) == "USD" ? "$" : "¥"
            u.balance = money(num(b["total_balance"]) ?? 0, cur)
            u.plan = "API"

        case "OpenRouter":
            let (c, j) = await get("https://openrouter.ai/api/v1/key", headers: auth)
            guard c == 200, let data = valueAt("data", in: j) as? [String: Any] else { u.error = errorText(c); return u }
            let used = num(data["usage"]) ?? 0
            if let limit = num(data["limit"]), limit > 0 {
                // 키에 한도가 있으면 % 막대
                u.weekly = nil
                u.daily = UsageWindow(usedPercent: used / limit * 100, resetsAt: nil)
                u.balance = money(max(limit - used, 0), "$")
            } else {
                let (c2, j2) = await get("https://openrouter.ai/api/v1/credits", headers: auth)
                if c2 == 200, let total = num(valueAt("data.total_credits", in: j2)) {
                    let spent = num(valueAt("data.total_usage", in: j2)) ?? used
                    u.balance = money(total - spent, "$")
                } else {
                    u.balance = money(used, "$"); u.balanceLabel = "사용"
                }
            }
            u.plan = (data["is_free_tier"] as? Bool) == true ? "Free" : "API"

        case "Kimi":
            let (c, j) = await get("https://api.moonshot.ai/v1/users/me/balance", headers: auth)
            guard c == 200, let v = num(valueAt("data.available_balance", in: j)) else { u.error = errorText(c); return u }
            u.balance = money(v, "$")
            u.plan = "API"

        case "SiliconFlow":
            let (c, j) = await get("https://api.siliconflow.cn/v1/user/info", headers: auth)
            guard c == 200, let v = num(valueAt("data.totalBalance", in: j)) ?? num(valueAt("data.balance", in: j)) else {
                u.error = errorText(c); return u
            }
            u.balance = money(v, "¥")
            u.plan = "API"

        default:
            u.error = "지원 안 함"; return u
        }
        u.updatedAt = Date()
        return u
    }

    static func fetch(custom s: CustomService) async -> AIUsage {
        var u = AIUsage(service: s.serviceID)
        guard !s.url.isEmpty, !s.valuePath.isEmpty else { u.error = "설정에서 주소와 값 위치를 넣어줘"; return u }
        let (c, j) = await get(s.url, headers: [s.headerName: s.headerValue])
        guard c == 200 else { u.error = errorText(c); return u }
        guard let raw = valueAt(s.valuePath, in: j) else { u.error = "값 위치(\(s.valuePath))를 못 찾음"; return u }
        if let v = num(raw) {
            if !s.limitPath.isEmpty, let limit = num(valueAt(s.limitPath, in: j)), limit > 0 {
                u.daily = UsageWindow(usedPercent: v / limit * 100, resetsAt: nil)
                u.balance = "\(money(v, s.prefix)) / \(money(limit, s.prefix))"
                u.balanceLabel = "사용"
            } else {
                u.balance = money(v, s.prefix)
                u.balanceLabel = "값"
            }
        } else {
            u.balance = "\(raw)"; u.balanceLabel = "값"
        }
        u.updatedAt = Date()
        return u
    }

    static func errorText(_ code: Int) -> String {
        switch code {
        case -1: return "네트워크 오류"
        case 401, 403: return "API 키가 틀렸거나 권한 없음"
        case 404: return "주소를 찾을 수 없음 (404)"
        case 429: return "요청이 너무 많음 (429)"
        default: return "응답 오류 \(code)"
        }
    }
}

// MARK: - 폴더 감시 (파일이 바뀌는 즉시 알려줌)

final class DirWatcher {
    private var stream: FSEventStreamRef?
    private let handler: () -> Void

    init?(path: String, latency: Double = 0.5, handler: @escaping () -> Void) {
        self.handler = handler
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<DirWatcher>.fromOpaque(info).takeUnretainedValue().handler()
        }
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
        guard let stream else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }
}

// MARK: - YouTube Music (Chrome)
// Chrome에 열린 music.youtube.com 탭(YouTube Music 앱 포함)에서 곡 정보를 읽고 버튼을 누른다.
// 필요한 것: ① "NotchIsland가 Chrome을 제어" 허용 1번 ② Chrome 보기 → 개발자 → "Apple Events의 JavaScript 허용"
// Chrome이 꺼져 있으면 아무것도 안 함 (켜지 않음)

struct NowPlaying: Equatable {
    var title = ""
    var artist = ""
    var artwork: URL?
    var playing = false
    var position: Double = 0
    var duration: Double = 0
    var readAt = Date()
    /// 마지막으로 읽은 뒤 흐른 시간만큼 진행 위치를 추정
    func progress(at now: Date) -> Double {
        guard duration > 0 else { return 0 }
        let p = position + (playing ? now.timeIntervalSince(readAt) : 0)
        return min(max(p / duration, 0), 1)
    }
}

enum MusicStatus: Equatable {
    case idle            // Chrome이 꺼져 있거나 YouTube Music 탭이 없음
    case ok
    case needJS(String)  // Chrome 설정에서 JavaScript 허용이 꺼짐 (탭 제목만 앎)
    case denied          // 자동화 허용이 거부됨
}

enum MusicBridge {
    static let chromeID = "com.google.Chrome"
    static let ytmAppID = "com.google.Chrome.app.cinhimbnkkaeohfgghhklpknlkffjgod"   // Chrome으로 설치한 YouTube Music 앱
    static let queue = DispatchQueue(label: "music.bridge")
    static var busy = false

    static var chromeRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: chromeID).isEmpty
    }

    // 재생 위치·길이는 하단 재생 바(#progress-bar)에서 읽음. <video>는 여러 곡이 이어 붙은 스트림이라
    // currentTime이 곡 시작에서 0이 아니고 duration도 버퍼가 늘 때마다 커져서 곡 위치와 안 맞음
    static let readJS = """
    (()=>{const ms=navigator.mediaSession,m=ms&&ms.metadata,v=document.querySelector('video');\
    const pb=document.querySelector('ytmusic-player-bar #progress-bar');\
    const bc=pb?parseFloat(pb.getAttribute('value')):NaN,bd=pb?parseFloat(pb.getAttribute('aria-valuemax')):NaN;\
    const ok=isFinite(bc)&&isFinite(bd)&&bd>0;\
    const art=m&&m.artwork&&m.artwork.length?m.artwork[m.artwork.length-1].src:'';\
    return JSON.stringify({t:m?m.title:'',a:m?m.artist:'',art:art,p:v?!v.paused:false,c:ok?bc:0,d:ok?bd:0});})()
    """
    static func clickJS(_ sel: String) -> String { "(()=>{const b=document.querySelector('\(sel)');if(b){b.click();return 'ok'}return 'none'})()" }

    // Chrome에 직접 말 걸기 (Scripting Bridge). 예전엔 osascript로 "Chrome"에 물었는데,
    // 자동화 도구가 띄운 화면 없는 Chrome(같은 번들 id)이 같이 떠 있으면 macOS가 그쪽으로 보내서
    // 탭을 못 찾는 일이 생겼음. 그래서 Chrome 프로세스를 하나씩 pid로 집어서 물어봄.
    final class EventErrors: NSObject, SBApplicationDelegate {
        var code = 0
        func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
            code = (error as NSError).code
            return nil
        }
    }

    enum TabResult { case ok(String), noJS(String), noTab, denied }

    /// 화면이 있는 Chrome들에서 첫 번째 YouTube Music 탭을 찾아 body를 실행 (탭 번호는 1부터)
    static func withMusicTab(_ body: (SBApplication, AnyObject, AnyObject, Int, EventErrors) -> TabResult) -> TabResult {
        var denied = false
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: chromeID)
        where a.activationPolicy != .prohibited {                 // 화면 없는(headless) Chrome은 건너뜀
            guard let app = SBApplication(processIdentifier: a.processIdentifier) else { continue }
            let errs = EventErrors()
            app.delegate = errs
            app.timeout = 300                                      // 1/60초 단위 → 5초
            let wins = (app.value(forKey: "windows") as? SBElementArray)?.compactMap { $0 as AnyObject } ?? []
            if errs.code == -1743 { denied = true; continue }      // 자동화 허용 거부
            for w in wins {
                let tabs = (w.value(forKey: "tabs") as? SBElementArray)?.compactMap { $0 as AnyObject } ?? []
                for (i, t) in tabs.enumerated() {
                    let url = t.value(forKey: "URL") as? String ?? ""
                    if url.hasPrefix("https://music.youtube.com") { return body(app, w, t, i + 1, errs) }
                }
            }
        }
        return denied ? .denied : .noTab
    }

    /// YouTube Music 탭에서 js를 실행하고 결과 문자열을 돌려줌
    static func runJS(_ js: String) -> TabResult {
        withMusicTab { _, _, tab, _, errs in
            errs.code = 0
            let r = tab.perform(NSSelectorFromString("executeJavascript:"), with: js)?.takeUnretainedValue() as? String
            if let r, errs.code == 0 { return .ok(r) }
            return .noJS(tab.value(forKey: "title") as? String ?? "")   // Chrome의 "Apple Events의 JavaScript 허용"이 꺼짐
        }
    }

    static func tag(_ r: TabResult) -> String {
        switch r {
        case .ok: return "ok"
        case .noJS: return "nojs"
        case .noTab: return "NOTAB"
        case .denied: return "denied"
        }
    }

    static var lastLogged = ""
    static func read(_ done: @escaping (MusicStatus, NowPlaying?) -> Void) {
        guard chromeRunning else { done(.idle, nil); return }
        guard !busy else { return }
        busy = true
        queue.async {
            let r = runJS(readJS)
            let result: (MusicStatus, NowPlaying?)
            switch r {
            case .ok(let out):
                if let d = out.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    var n = NowPlaying()
                    n.title = j["t"] as? String ?? ""
                    n.artist = j["a"] as? String ?? ""
                    n.artwork = (j["art"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
                    n.playing = j["p"] as? Bool ?? false
                    n.position = num(j["c"]) ?? 0
                    n.duration = num(j["d"]) ?? 0
                    result = n.title.isEmpty ? (.idle, nil) : (.ok, n)
                } else {
                    result = (.idle, nil)
                }
            case .noJS(let title):
                result = (.needJS(title.replacingOccurrences(of: " - YouTube Music", with: "")), nil)
            case .denied:
                result = (.denied, nil)
            case .noTab:
                result = (.idle, nil)
            }
            // 상태가 바뀔 때만 기록 (곡 제목·가수는 기록하지 않음)
            let t = tag(r)
            if t != lastLogged { lastLogged = t; Log.write("music \(t)") }
            DispatchQueue.main.async { busy = false; done(result.0, result.1) }
        }
    }

    /// YouTube Music 탭(또는 앱 창)을 맨 앞으로. 없으면 Chrome에서 새로 염
    static func focus() {
        queue.async {
            let r: TabResult = chromeRunning ? withMusicTab { app, win, _, index, _ in
                win.setValue(index, forKey: "activeTabIndex")
                win.setValue(1, forKey: "index")
                app.activate()
                return .ok("OK")
            } : .noTab
            Log.write("music focus -> \(tag(r))")
            if case .ok = r { return }
            DispatchQueue.main.async { openFallback() }
        }
    }

    /// 탭을 못 찾았을 때: 설치된 YouTube Music 앱(PWA)이 있으면 그걸 열고, 없으면 Chrome에서 사이트를 염
    static func openFallback() {
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        if let pwa = ws.urlForApplication(withBundleIdentifier: ytmAppID) {
            ws.openApplication(at: pwa, configuration: cfg)
            return
        }
        guard let site = URL(string: "https://music.youtube.com") else { return }
        if let chrome = ws.urlForApplication(withBundleIdentifier: chromeID) {
            ws.open([site], withApplicationAt: chrome, configuration: cfg)
        } else {
            ws.open(site)
        }
    }

    enum Action { case toggle, next, previous }
    static func send(_ a: Action, then: @escaping () -> Void) {
        guard chromeRunning else { return }
        let sel: String
        switch a {
        case .toggle:   sel = "#play-pause-button"
        case .next:     sel = "ytmusic-player-bar .next-button"
        case .previous: sel = "ytmusic-player-bar .previous-button"
        }
        queue.async {
            let r = runJS(clickJS(sel))
            var detail = tag(r)
            if case .ok(let out) = r { detail = out }
            Log.write("music action \(a) -> \(detail)")
            DispatchQueue.main.async(execute: then)
        }
    }
}

// MARK: - 위젯 종류

enum WidgetKind: String, CaseIterable, Codable, Identifiable {
    case aiUsage, clock, apps, music
    var id: String { rawValue }
    var title: String {
        switch self {
        case .aiUsage: return "AI 사용량"
        case .clock:   return "시계"
        case .apps:    return "앱 바로가기"
        case .music:   return "YouTube Music"
        }
    }
    var icon: String {
        switch self {
        case .aiUsage: return "gauge.with.dots.needle.50percent"
        case .clock:   return "clock"
        case .apps:    return "square.grid.2x2"
        case .music:   return "music.note"
        }
    }
    var height: CGFloat {
        switch self {
        case .aiUsage: return 128
        case .clock:   return 56
        case .apps:    return 60
        case .music:   return 76
        }
    }
}

// MARK: - 상태

enum IslandStage { case closed, minimal, full }

@MainActor
final class IslandModel: ObservableObject {
    @Published var stage: IslandStage = .closed
    @Published var editing = false
    @Published var now = Date()
    @Published var nowPlaying: NowPlaying?
    @Published var musicStatus: MusicStatus = .idle
    @Published var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var refreshing = false
    @Published var glassOn = UserDefaults.standard.object(forKey: "glassOn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(glassOn, forKey: "glassOn") }
    }

    @Published var widgets: [WidgetKind] { didSet { save() } }
    @Published var apps: [String] { didSet { save() } }
    @Published var usages: [String: AIUsage] { didSet { save() } }
    @Published var enabledServices: [String] { didSet { save() } }     // 노치에 보일 AI 서비스(순서대로)
    @Published var claudeConnected: Bool { didSet { save() } }         // "연결하기"를 눌렀는지
    // API 키 · 직접 추가 서비스 — 비밀값이라 나만 읽을 수 있는 파일(0600)에 저장
    @Published var apiKeys: [String: String] { didSet { saveSecrets() } }
    @Published var customs: [CustomService] { didSet { saveSecrets() } }

    let notchSize: CGSize
    private let d = UserDefaults.standard

    struct Secrets: Codable { var apiKeys: [String: String] = [:]; var customs: [CustomService] = [] }
    static let secretsURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotchIsland")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("secrets.json")
    }()

    init(notchSize: CGSize) {
        self.notchSize = notchSize
        let raw = d.stringArray(forKey: "widgets") ?? ["aiUsage", "clock", "apps"]
        widgets = raw.compactMap(WidgetKind.init(rawValue:))
        apps = d.stringArray(forKey: "apps") ?? []
        var loaded: [String: AIUsage] = [:]
        if let data = d.data(forKey: "usages"), let u = try? JSONDecoder().decode([String: AIUsage].self, from: data) {
            loaded = u
        }
        usages = loaded
        enabledServices = d.stringArray(forKey: "enabledServices") ?? ["Claude", "ChatGPT", "Gemini"]
        // 예전 버전에서 이미 Claude를 쓰고 있었다면 연결된 것으로 간주
        claudeConnected = d.object(forKey: "claudeConnected") as? Bool ?? (loaded["Claude"]?.hasData ?? false)
        let s = (try? Data(contentsOf: Self.secretsURL)).flatMap { try? JSONDecoder().decode(Secrets.self, from: $0) } ?? Secrets()
        apiKeys = s.apiKeys
        customs = s.customs
    }

    private func save() {
        d.set(widgets.map(\.rawValue), forKey: "widgets")
        d.set(apps, forKey: "apps")
        d.set(enabledServices, forKey: "enabledServices")
        d.set(claudeConnected, forKey: "claudeConnected")
        if let data = try? JSONEncoder().encode(usages) { d.set(data, forKey: "usages") }
    }

    private func saveSecrets() {
        guard let data = try? JSONEncoder().encode(Secrets(apiKeys: apiKeys, customs: customs)) else { return }
        try? data.write(to: Self.secretsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.secretsURL.path)
    }

    // 서비스 이름 (직접 추가한 건 사용자가 정한 이름)
    func name(of id: String) -> String {
        if let c = customs.first(where: { $0.serviceID == id }) { return c.name.isEmpty ? "직접 추가" : c.name }
        return serviceCatalog.first { $0.id == id }?.name ?? id
    }

    // 존재하는 서비스만 (지운 직접 추가 서비스는 제외)
    var visibleServices: [String] {
        enabledServices.filter { id in
            serviceCatalog.contains { $0.id == id } || customs.contains { $0.serviceID == id }
        }
    }

    func toggleService(_ id: String) {
        if let i = enabledServices.firstIndex(of: id) { enabledServices.remove(at: i) }
        else { enabledServices.append(id); refresh(id, minInterval: 0) }
    }
    func moveService(_ id: String, by delta: Int) {
        guard let i = enabledServices.firstIndex(of: id), enabledServices.indices.contains(i + delta) else { return }
        enabledServices.swapAt(i, i + delta)
    }

    func connectClaude() {
        claudeConnected = true
        refresh("Claude", minInterval: 0)
    }

    // AI 사용량 위젯 높이: 한 줄에 3칸, 최대 3줄
    // 카드 안에 한도 줄이 3개(예: Claude의 Fable 주간)인 칸이 있는 줄만 더 높게
    static let cardHeight: CGFloat = 134, tallCardHeight: CGFloat = 170, cardGap: CGFloat = 8
    var aiRowList: [[String]] {
        let list = Array(visibleServices.prefix(9))
        return stride(from: 0, to: list.count, by: 3).map { Array(list[$0..<min($0 + 3, list.count)]) }
    }
    func cardHeight(row: [String]) -> CGFloat {
        row.contains { usages[$0]?.modelWeekly != nil } ? Self.tallCardHeight : Self.cardHeight
    }
    func widgetHeight(_ k: WidgetKind) -> CGFloat {
        if k == .aiUsage {
            let rows = aiRowList
            return rows.isEmpty ? 50 : rows.map(cardHeight).reduce(0, +) + CGFloat(rows.count - 1) * Self.cardGap
        }
        return k.height
    }

    // 단계별 섬 크기
    let fullWidth: CGFloat = 680
    func size(for stage: IslandStage) -> CGSize {
        switch stage {
        case .closed:  return notchSize
        case .minimal: return CGSize(width: notchSize.width + 240, height: notchSize.height + 44)
        case .full:
            let top = notchSize.height + 14, toolbar: CGFloat = 34, bottom: CGFloat = 14, gap: CGFloat = 10
            let body: CGFloat
            if editing {
                body = CGFloat(WidgetKind.allCases.count + 2) * 40 + 2   // +2줄: 리퀴드 글래스, AI 서비스 관리
            } else if widgets.isEmpty {
                body = 60
            } else {
                body = widgets.map(widgetHeight).reduce(0, +) + gap * CGFloat(widgets.count - 1)
            }
            return CGSize(width: fullWidth, height: top + body + gap + toolbar + bottom)
        }
    }

    // 로그인 시 자동 실행
    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { Log.write("login item error \(error.localizedDescription)") }
        loginEnabled = SMAppService.mainApp.status == .enabled
    }

    // 위젯 편집
    func toggle(_ k: WidgetKind) {
        if let i = widgets.firstIndex(of: k) { widgets.remove(at: i) } else { widgets.append(k) }
    }
    func move(_ k: WidgetKind, by delta: Int) {
        guard let i = widgets.firstIndex(of: k) else { return }
        let j = i + delta
        guard widgets.indices.contains(j) else { return }
        widgets.swapAt(i, j)
    }

    // 앱 바로가기
    // 노치 섬보다 한 층 위 — 다른 창이 섬에 가려지지 않게
    static let aboveIsland = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    private var openPanel: NSOpenPanel?

    func pickApps() {
        // 1) 섬을 먼저 닫고  2) 앱을 멈추지 않는 방식(begin)으로  3) 섬보다 위층에 띄움
        stage = .closed
        editing = false
        if let p = openPanel { p.makeKeyAndOrderFront(nil); return }   // 이미 열려 있으면 앞으로
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.allowedContentTypes = [.application]
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.prompt = "노치에 추가"
        p.level = Self.aboveIsland
        openPanel = p
        p.begin { [weak self] resp in
            guard let self else { return }
            if resp == .OK {
                for u in p.urls where !self.apps.contains(u.path) { self.apps.append(u.path) }
            }
            self.openPanel = nil
        }
    }

    // AI 사용량 새로고침 — 서비스마다 따로, minInterval 안에 다시 부르면 건너뜀
    static let services = ["Claude", "ChatGPT", "Gemini"]
    private var inFlight: Set<String> = []
    private var lastAttempt: [String: Date] = [:]     // 서비스별 마지막으로 물어본 시각

    func refresh(_ service: String, minInterval: TimeInterval) {
        guard widgets.contains(.aiUsage), visibleServices.contains(service), !inFlight.contains(service) else { return }
        let now = Date()
        if let t = lastAttempt[service], now.timeIntervalSince(t) < minInterval { return }
        // Claude는 사용자가 "연결하기"를 누르기 전엔 키체인을 건드리지 않음 (허용 창 방지)
        if service == "Claude" && !claudeConnected {
            var u = AIUsage(service: "Claude"); u.needsConnect = true
            merge(u); return
        }
        inFlight.insert(service)
        refreshing = true
        lastAttempt[service] = now
        let key = apiKeys[service] ?? ""
        let custom = customs.first { $0.serviceID == service }
        Task {
            let new: AIUsage
            switch service {
            case "Claude":
                let manual = minInterval == 0     // 새로고침 버튼일 때만 거부된 키체인을 다시 물어봄
                new = await Task.detached { await ClaudeProvider.fetch(manual: manual) }.value
            case "ChatGPT": new = await Task.detached { CodexProvider.fetch() }.value
            case "Gemini":  new = await Task.detached { await AntigravityProvider.fetch() }.value
            default:
                if let custom { new = await KeyProvider.fetch(custom: custom) }
                else { new = await KeyProvider.fetch(id: service, key: key) }
            }
            // 너무 자주 물어봐서 거절(429)되면 1분 쉬기
            // (서버 거절 시 쉬는 시간은 각 서비스 쪽에서 관리)
            merge(new)
            inFlight.remove(service)
            refreshing = !inFlight.isEmpty
        }
    }

    // YouTube Music — 음악 위젯이 켜져 있을 때만 읽음
    func refreshMusic() {
        guard widgets.contains(.music) else { return }
        MusicBridge.read { [weak self] status, np in
            guard let self else { return }
            if self.musicStatus != status { self.musicStatus = status }
            if let np {
                // 진행 위치만 조금 바뀐 거면 화면 추정값을 그대로 둠 (1초마다 다시 그리지 않게)
                if let old = self.nowPlaying, old.title == np.title, old.playing == np.playing,
                   abs(old.progress(at: np.readAt) * old.duration - np.position) < 2 { return }
                self.nowPlaying = np
            } else if status == .idle {
                self.nowPlaying = nil
            }
        }
    }
    func musicAction(_ a: MusicBridge.Action) {
        if a == .toggle, var n = nowPlaying {    // 누르자마자 화면부터 바꿈
            n.position = n.progress(at: Date()) * n.duration; n.readAt = Date(); n.playing.toggle(); nowPlaying = n
        }
        MusicBridge.send(a) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.refreshMusic() }
        }
    }

    func refreshUsage(force: Bool = false) {
        for s in visibleServices { refresh(s, minInterval: force ? 0 : (s == "Claude" ? 60 : 5)) }   // 섬을 열 때 Claude는 1분 넘었을 때만
    }

    // 사용량 카드를 누르면 그 AI의 앱을 실행 (앱이 없으면 웹사이트)
    // 앱 이름이 아니라 번들 id로 찾음: ChatGPT 앱은 Codex가 합쳐진 앱이라 id가 com.openai.codex
    static let serviceLaunch: [String: (apps: [String], web: String)] = [
        "Claude":      (["com.anthropic.claudefordesktop"], "https://claude.ai"),
        "ChatGPT":     (["com.openai.codex", "com.openai.chat"], "https://chatgpt.com/codex"),
        "Gemini":      (["com.google.antigravity", "com.google.antigravity-ide"], "https://antigravity.google"),
        "DeepSeek":    ([], "https://platform.deepseek.com/usage"),
        "OpenRouter":  ([], "https://openrouter.ai/activity"),
        "Kimi":        ([], "https://platform.moonshot.ai/console"),
        "SiliconFlow": ([], "https://cloud.siliconflow.cn"),
    ]
    func openService(_ id: String) {
        guard let t = Self.serviceLaunch[id] else { return }     // 직접 추가한 서비스는 열 곳을 모름
        stage = .closed
        let ws = NSWorkspace.shared
        // 이미 실행 중인 쪽을 먼저, 아니면 설치된 순서대로
        let running = t.apps.first { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        if let bid = running ?? t.apps.first(where: { ws.urlForApplication(withBundleIdentifier: $0) != nil }),
           let url = ws.urlForApplication(withBundleIdentifier: bid) {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            ws.openApplication(at: url, configuration: cfg)
            Log.write("open app \(bid)")
        } else if let url = URL(string: t.web) {
            ws.open(url)
            Log.write("open web \(id)")
        }
    }

    // 설정 창
    func openSettings() {
        stage = .closed        // 섬이 설정 창을 가리지 않게 먼저 닫기
        editing = false
        SettingsWindow.show(model: self)
    }

    // 실패하면 이전 숫자는 남기고 오류 문구만 바꿈
    private func merge(_ new: AIUsage) {
        var result = new
        if !new.hasData, var old = usages[new.service], old.hasData {
            old.error = new.error
            old.plan = new.plan ?? old.plan
            result = old
        }
        if usages[new.service] != result { usages[new.service] = result }
    }
}

// MARK: - 공통 표시 도우미

func effectivePercent(_ w: UsageWindow, now: Date) -> Double {
    if let r = w.resetsAt, r < now { return 0 }      // 초기화 시간이 지났으면 0
    return min(max(w.usedPercent, 0), 100)
}

func resetText(_ d: Date?, now: Date) -> String {
    guard let d else { return "" }
    let s = d.timeIntervalSince(now)
    if s <= 0 { return "초기화됨" }
    let h = Int(s) / 3600, m = (Int(s) % 3600) / 60
    if h >= 24 {
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR"); f.dateFormat = "M/d(E) HH:mm"
        return f.string(from: d)
    }
    return h > 0 ? "\(h)시간 \(m)분 후" : "\(max(m, 1))분 후"
}

func agoText(_ d: Date?, now: Date) -> String {
    guard let d else { return "" }
    let s = Int(now.timeIntervalSince(d))
    if s < 90 { return "방금" }
    if s < 3600 { return "\(s / 60)분 전" }
    if s < 86400 { return "\(s / 3600)시간 전" }
    return "\(s / 86400)일 전"
}

func levelColor(_ p: Double) -> Color { p < 50 ? .green : (p < 80 ? .orange : .red) }

// 서비스 로고 — 설치된 앱 안의 배경 없는 로고를 그때그때 불러옴 (앱이 없으면 색 동그라미)
@MainActor enum Logos {
    static var cache: [String: (NSImage, Bool)?] = [:]   // (이미지, 단색 템플릿인지)
    static func get(_ s: String) -> (NSImage, Bool)? {
        if let c = cache[s] { return c }
        var r: (NSImage, Bool)?
        switch s {
        case "Claude":
            if let i = NSImage(contentsOfFile: "/Applications/Claude.app/Contents/Resources/TrayIconTemplate@3x.png") { r = (i, true) }
        case "ChatGPT":
            if let i = NSImage(contentsOfFile: "/Applications/ChatGPT.app/Contents/Resources/chatgptTemplate@2x.png") { r = (i, true) }
        case "Gemini":
            if let i = Bundle(path: "/Applications/Gemini.app")?.image(forResource: "AppIcon_Assets/gemini") { r = (i, false) }
        default:
            // 같은 이름의 앱이 설치돼 있으면 그 앱 아이콘 (예: /Applications/DeepSeek.app)
            let path = "/Applications/\(s).app"
            if FileManager.default.fileExists(atPath: path) { r = (NSWorkspace.shared.icon(forFile: path), false) }
        }
        cache[s] = r
        return r
    }
}

struct ServiceLogo: View {
    let service: String
    let size: CGFloat
    var body: some View {
        if let (img, template) = Logos.get(service) {
            if template {
                Image(nsImage: img).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                    .foregroundStyle(service == "Claude" ? serviceColor(service) : .white)
                    .frame(width: size, height: size)
            } else {
                Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
                    .frame(width: size, height: size)
            }
        } else {
            // 로고가 없으면 이름 첫 글자 동그라미
            Circle().fill(serviceColor(service))
                .frame(width: size, height: size)
                .overlay(Text(String(displayName.prefix(1))).font(.system(size: size * 0.6, weight: .bold)))
        }
    }
    var displayName: String { service.hasPrefix("custom:") ? "★" : service }
}

func serviceColor(_ s: String) -> Color {
    switch s {
    case "Claude":      return Color(red: 0.85, green: 0.47, blue: 0.34)
    case "ChatGPT":     return Color(red: 0.30, green: 0.78, blue: 0.62)
    case "Gemini":      return Color(red: 0.36, green: 0.55, blue: 1.0)
    case "DeepSeek":    return Color(red: 0.30, green: 0.42, blue: 0.95)
    case "OpenRouter":  return Color(red: 0.45, green: 0.45, blue: 0.55)
    case "Kimi":        return Color(red: 0.20, green: 0.20, blue: 0.25)
    case "SiliconFlow": return Color(red: 0.55, green: 0.35, blue: 0.95)
    default:
        // 직접 추가한 서비스는 이름으로 색을 고름
        let palette: [Color] = [.pink, .teal, .indigo, .mint, .orange, .purple]
        return palette[s.unicodeScalars.reduce(0) { $0 + Int($1.value) } % palette.count]   // 실행할 때마다 같은 색
    }
}

// MARK: - 화면

struct IslandView: View {
    @ObservedObject var model: IslandModel
    var onQuit: () -> Void

    var body: some View {
        let s = model.size(for: model.stage)
        let radius: CGFloat = model.stage == .closed ? 10 : (model.stage == .minimal ? 22 : 30)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: model.stage == .closed ? 0 : 8,
            bottomLeadingRadius: radius,
            bottomTrailingRadius: radius,
            topTrailingRadius: model.stage == .closed ? 0 : 8
        )
        let closed = model.stage == .closed

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                // 닫힘이거나 글래스를 껐으면 검정, 켰으면 리퀴드 글래스
                let solid = closed || !model.glassOn
                shape.fill(.black).opacity(solid ? 1 : 0)
                Color.clear
                    .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: shape)
                    .opacity(solid ? 0 : 1)

                content
                    // 미니멀은 예전 간격(+6), 풀은 노치와 여유 있게(+12)
                    .padding(.top, model.notchSize.height + (model.stage == .minimal ? 6 : 12))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .opacity(closed ? 0 : 1)
            }
            .frame(width: s.width, height: s.height)
            .clipShape(shape)
            .contentShape(shape)
            .onTapGesture {
                if model.stage == .minimal { model.stage = .full; model.refreshUsage() }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: model.stage)
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: model.editing)
        .animation(.spring(response: 0.42, dampingFraction: 0.8), value: model.widgets)
        .foregroundStyle(.white)
        .ignoresSafeArea()
    }

    @ViewBuilder var content: some View {
        switch model.stage {
        case .closed:  EmptyView()
        case .minimal: MinimalView(model: model).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
        case .full:    full.transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
        }
    }

    var full: some View {
        VStack(spacing: 10) {
            if model.editing {
                EditView(model: model)
            } else if model.widgets.isEmpty {
                Text("⚙ 위젯 편집에서 보고 싶은 위젯을 켜줘")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ForEach(model.widgets) { k in
                    widget(k).frame(height: model.widgetHeight(k))
                }
            }
            toolbar
        }
    }

    @ViewBuilder func widget(_ k: WidgetKind) -> some View {
        switch k {
        case .aiUsage: AIUsageWidget(model: model)
        case .clock:   ClockWidget(now: model.now)
        case .apps:    AppsWidget(model: model)
        case .music:   MusicWidget(model: model)
        }
    }

    var toolbar: some View {
        HStack(spacing: 8) {
            Button { model.editing.toggle(); Log.write("tap edit -> \(model.editing)") } label: {
                Pill(icon: model.editing ? "checkmark" : "slider.horizontal.3",
                     label: model.editing ? "완료" : "위젯 편집", color: .white)
            }.buttonStyle(.plain)
            if model.widgets.contains(.aiUsage) && !model.editing {
                Button { model.refreshUsage(force: true) } label: {
                    Pill(icon: "arrow.clockwise", label: model.refreshing ? "불러오는 중…" : "새로고침", color: .white)
                }.buttonStyle(.plain).disabled(model.refreshing)
            }
            Spacer()
            Button { model.setLogin(!model.loginEnabled) } label: {
                Pill(icon: model.loginEnabled ? "checkmark.circle.fill" : "circle",
                     label: "로그인 시 자동 실행", color: model.loginEnabled ? .green : .gray)
            }.buttonStyle(.plain)
            Button(action: onQuit) {
                Image(systemName: "power").font(.system(size: 12, weight: .bold))
                    .frame(width: 30, height: 30)
                    .background(.red.opacity(0.25), in: Circle())
            }.buttonStyle(.plain).help("종료")
        }
        .frame(height: 34)
    }
}

// MARK: 미니멀 — 첫 번째 위젯의 요약

struct MinimalView: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        HStack(spacing: 12) {
            switch model.widgets.first {
            case .aiUsage:
                ForEach(model.visibleServices.prefix(3), id: \.self) { s in
                    MiniGauge(service: s, name: model.name(of: s), usage: model.usages[s], now: model.now)
                }
            case .clock:
                Text(model.now, format: .dateTime.hour().minute()).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                Text(model.now, format: .dateTime.month().day().weekday()).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
            case .apps:
                ForEach(model.apps.prefix(6), id: \.self) { p in
                    Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 22, height: 22)
                }
            case .music:
                if let n = model.nowPlaying {
                    AlbumArt(size: 26, url: n.artwork)
                    Text(n.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(n.artist).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                    Equalizer(playing: n.playing)
                } else {
                    AlbumArt(size: 26)
                    Text("재생 중인 음악 없음").font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
                }
            case nil:
                Text("위젯 없음").font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
            }
            Spacer(minLength: 0)
            Text("클릭해서 펼치기").font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
        }
    }
}

// 디버그 실행(--debug-stage)일 때 화면 위치를 로그에 남김 — 사진 없이 겹침 확인용
let debugStage = CommandLine.arguments.firstIndex(of: "--debug-stage").flatMap {
    CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil
}

extension View {
    @ViewBuilder func debugFrame(_ name: String) -> some View {
        if debugStage != nil {
            self.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { r in
                Log.write("frame \(name) x=\(Int(r.minX))..\(Int(r.maxX)) y=\(Int(r.minY))..\(Int(r.maxY))")
            }
        } else { self }
    }
}

struct MiniGauge: View {
    let service: String
    let name: String
    let usage: AIUsage?
    let now: Date
    var body: some View {
        gauge.debugFrame("mini \(service)")
    }
    @ViewBuilder var gauge: some View {
        let w = usage?.fiveHour ?? usage?.daily ?? usage?.weekly
        let p = w.map { effectivePercent($0, now: now) }
        HStack(spacing: 5) {
            if p != nil || usage?.balance == nil {
                ZStack {
                    Circle().stroke(.white.opacity(0.15), lineWidth: 3)
                    Circle().trim(from: 0, to: (p ?? 0) / 100)
                        .stroke(p.map(levelColor) ?? .gray, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 18, height: 18)
            } else {
                ServiceLogo(service: service, size: 16)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.system(size: 9)).foregroundStyle(serviceColor(service)).lineLimit(1)
                Text(p.map { "\(Int($0.rounded()))%" } ?? usage?.balance ?? "–")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1)
            }
        }
    }
}

// MARK: AI 사용량 위젯

struct AIUsageWidget: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        let rows = model.aiRowList      // 한 줄 3칸 × 최대 3줄
        if rows.isEmpty {
            Button { model.openSettings() } label: {
                Text("설정에서 볼 AI 서비스를 골라줘").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.buttonStyle(.plain)
        } else {
            VStack(spacing: IslandModel.cardGap) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.self) { s in
                            UsageCard(service: s, name: model.name(of: s), usage: model.usages[s], now: model.now,
                                      onConnect: { model.connectClaude() },
                                      clickable: IslandModel.serviceLaunch[s] != nil && !model.editing
                                                 && model.usages[s]?.needsConnect != true)
                                .contentShape(Rectangle())
                                .onTapGesture {      // "연결하기" 버튼은 버튼이 먼저 받음
                                    guard !model.editing, model.usages[s]?.needsConnect != true else { return }
                                    model.openService(s)
                                }
                                .help(IslandModel.serviceLaunch[s] == nil ? "" : "눌러서 \(model.name(of: s)) 열기")
                                .debugFrame("card \(s)")
                        }
                        // 마지막 줄이 3칸보다 적으면 빈 자리로 폭 맞추기
                        ForEach(0..<(3 - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
                    }
                    .frame(height: model.cardHeight(row: row))
                }
            }
        }
    }
}

/// 눌러서 뭔가 여는 카드: 마우스를 올리면 살짝 커지고 밝아지며 테두리가 생김
struct HoverCard: ViewModifier {
    var color: Color
    var enabled = true
    @State private var hovered = false
    func body(content: Content) -> some View {
        let lit = enabled && hovered
        content
            .background(.white.opacity(lit ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .strokeBorder(color.opacity(lit ? 0.7 : 0), lineWidth: 1.2))
            .scaleEffect(lit ? 1.035 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: lit)
            .onHover { hovered = $0 }
    }
}

struct UsageCard: View {
    let service: String
    let name: String
    let usage: AIUsage?
    let now: Date
    var onConnect: () -> Void = {}
    var clickable = false          // 눌러서 앱을 열 수 있는 카드면 마우스를 올렸을 때 반응
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ServiceLogo(service: service, size: 15)
                Text(name).font(.system(size: 12, weight: .bold)).lineLimit(1)
                Spacer(minLength: 0)
                if let plan = usage?.plan {
                    Text(plan).font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(serviceColor(service).opacity(0.3), in: Capsule())
                }
            }
            if usage?.needsConnect == true {
                // 키체인 허용 창은 이 버튼을 눌렀을 때만 뜸
                Spacer(minLength: 0)
                Button(action: onConnect) {
                    Text("연결하기").font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(serviceColor(service).opacity(0.45), in: Capsule())
                }.buttonStyle(.plain)
                Text("허용 창이 뜨면 \"항상 허용\"을 눌러줘")
                    .font(.system(size: 8)).foregroundStyle(.white.opacity(0.45)).lineLimit(2)
                Spacer(minLength: 0)
            } else if let u = usage, u.hasData {
                if let b = u.balance {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(u.balanceLabel ?? "잔액").font(.system(size: 9)).foregroundStyle(.white.opacity(0.6))
                        Text(b).font(.system(size: 17, weight: .bold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
                if let w = u.fiveHour { UsageRow(label: "5시간", window: w, now: now) }
                if let w = u.weekly   { UsageRow(label: "주간", window: w, now: now) }
                if let w = u.modelWeekly { UsageRow(label: "\(u.modelWeeklyName ?? "모델") 주간", window: w, now: now) }
                if let w = u.daily    { UsageRow(label: u.balance == nil ? "일일" : "사용률", window: w, now: now) }
                Spacer(minLength: 0)
                Text(u.error.map { "⚠︎ \($0)" } ?? "\(agoText(u.updatedAt, now: now)) 기록")
                    .font(.system(size: 9)).foregroundStyle(u.error == nil ? .white.opacity(0.4) : .orange.opacity(0.8))
                    .lineLimit(1)
            } else {
                Spacer(minLength: 0)
                Text(usage?.error ?? "불러오는 중…")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(HoverCard(color: serviceColor(service), enabled: clickable))
    }
}

struct UsageRow: View {
    let label: String
    let window: UsageWindow
    let now: Date
    var body: some View {
        let p = effectivePercent(window, now: now)
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.system(size: 9)).foregroundStyle(.white.opacity(0.6))
                Spacer(minLength: 0)
                Text("\(Int(p.rounded()))%").font(.system(size: 10, weight: .semibold)).monospacedDigit()
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule().fill(levelColor(p)).frame(width: g.size.width * p / 100)
                }
            }
            .frame(height: 4)
            if window.resetsAt != nil {
                Text("초기화 " + resetText(window.resetsAt, now: now))
                    .font(.system(size: 8)).foregroundStyle(.white.opacity(0.45))
            }
        }
    }
}

// MARK: 시계 위젯

struct ClockWidget: View {
    let now: Date
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(now, format: .dateTime.hour().minute())
                .font(.system(size: 32, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(now, format: .dateTime.year().month().day().weekday(.wide))
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: 앱 바로가기 위젯

struct AppsWidget: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        HStack(spacing: 10) {
            ForEach(model.apps, id: \.self) { path in
                Button {
                    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
                    model.stage = .closed
                } label: {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                        .resizable().frame(width: 38, height: 38)
                }
                .buttonStyle(.plain)
                .help(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
                .contextMenu {
                    Button("노치에서 제거") { model.apps.removeAll { $0 == path } }
                }
            }
            Button { model.pickApps() } label: {
                Image(systemName: "plus").font(.system(size: 16, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).help("앱 추가")
            if model.apps.isEmpty {
                Text("+를 눌러 자주 쓰는 앱을 추가해줘 · 우클릭하면 제거")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: 음악 위젯 (YouTube Music)

struct MusicWidget: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        HStack(spacing: 12) {
            if let n = model.nowPlaying {
                AlbumArt(size: 52, url: n.artwork)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(n.title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Equalizer(playing: n.playing)
                    }
                    Text(n.artist).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                    ProgressView(value: n.progress(at: model.now)).tint(.white).controlSize(.small)
                }
                HStack(spacing: 4) {
                    control("backward.fill", 15) { model.musicAction(.previous) }
                    control(n.playing ? "pause.fill" : "play.fill", 20) { model.musicAction(.toggle) }
                    control("forward.fill", 15) { model.musicAction(.next) }
                }
            } else {
                AlbumArt(size: 52)
                VStack(alignment: .leading, spacing: 4) { message }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(HoverCard(color: Color(red: 1.0, green: 0.25, blue: 0.25), enabled: !model.editing))
        .contentShape(Rectangle())
        .onTapGesture {      // 재생 버튼들은 버튼이 먼저 받음
            guard !model.editing else { return }
            model.stage = .closed
            MusicBridge.focus()
        }
        .help("눌러서 YouTube Music 열기")
    }

    func control(_ icon: String, _ size: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size)).frame(width: 34, height: 34).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder var message: some View {
        let dim = Color.white.opacity(0.55)
        switch model.musicStatus {
        case .needJS(let title):
            Text(title.isEmpty ? "YouTube Music" : title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            Text("Chrome 메뉴 보기 → 개발자 → 'Apple Events의 JavaScript 허용'을 켜면 곡 정보와 버튼이 나와요")
                .font(.system(size: 10)).foregroundStyle(dim).lineLimit(2)
        case .denied:
            Text("Chrome 제어 허용이 꺼져 있어요").font(.system(size: 12, weight: .semibold))
            Text("시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 NotchIsland의 Google Chrome을 켜주세요")
                .font(.system(size: 10)).foregroundStyle(dim).lineLimit(2)
        default:
            Text("재생 중인 음악 없음").font(.system(size: 12, weight: .semibold))
            Text("Chrome이나 YouTube Music 앱에서 music.youtube.com을 틀면 여기 나와요")
                .font(.system(size: 10)).foregroundStyle(dim).lineLimit(2)
        }
    }
}

// MARK: 위젯 편집

struct EditView: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        let ordered = model.widgets + WidgetKind.allCases.filter { !model.widgets.contains($0) }
        VStack(spacing: 0) {
            ForEach(ordered) { k in
                let on = model.widgets.contains(k)
                HStack(spacing: 10) {
                    Image(systemName: k.icon).frame(width: 20)
                    Text(k.title).font(.system(size: 12, weight: .medium))
                    Spacer()
                    if on {
                        Button { model.move(k, by: -1) } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.plain).disabled(model.widgets.first == k)
                        Button { model.move(k, by: 1) } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.plain).disabled(model.widgets.last == k)
                    }
                    Toggle("", isOn: Binding(get: { on }, set: { _ in model.toggle(k) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                .opacity(on ? 1 : 0.55)
                .frame(height: 40)
                .padding(.horizontal, 12)
            }
            Divider().overlay(.white.opacity(0.15))
            HStack(spacing: 10) {
                Image(systemName: "drop.halffull").frame(width: 20)
                Text("Liquid Glass").font(.system(size: 12, weight: .medium))
                Spacer()
                Toggle("", isOn: $model.glassOn)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            .frame(height: 40)
            .padding(.horizontal, 12)
            Divider().overlay(.white.opacity(0.15))
            Button { model.openSettings() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "key.horizontal").frame(width: 20)
                    Text("AI 서비스 관리 (추가 · API 키)").font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(height: 40)
            .padding(.horizontal, 12)
        }
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - 설정 창 (글자 입력이 필요해서 일반 창으로 띄움)

@MainActor enum SettingsWindow {
    static var window: NSWindow?
    static func show(model: IslandModel) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 620),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "NotchIsland 설정"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SettingsView(model: model))
        w.center()
        w.level = IslandModel.aboveIsland
        w.makeKeyAndOrderFront(nil)
        window = w
    }
}

struct SettingsView: View {
    @ObservedObject var model: IslandModel
    @State private var draft = CustomService()

    var body: some View {
        Form {
            Section("노치에 보일 AI 서비스") {
                ForEach(serviceCatalog) { s in serviceRow(id: s.id, name: s.name, note: s.note, needsKey: s.kind == .apiKey) }
                ForEach(model.customs) { c in
                    serviceRow(id: c.serviceID, name: c.name.isEmpty ? "직접 추가" : c.name, note: c.url, needsKey: false, custom: c)
                }
                Text("한 줄에 3개씩, 최대 9개까지 보여. 위·아래 화살표로 순서를 바꿔.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                TextField("이름 (예: Perplexity)", text: $draft.name)
                TextField("조회 주소 (GET)", text: $draft.url)
                HStack {
                    TextField("헤더 이름", text: $draft.headerName).frame(width: 140)
                    SecureField("헤더 값 (예: Bearer 키)", text: $draft.headerValue)
                }
                TextField("값 위치 (예: data.balance)", text: $draft.valuePath)
                TextField("한도 위치 (선택, 채우면 % 막대)", text: $draft.limitPath)
                TextField("앞에 붙일 기호 (선택, 예: $)", text: $draft.prefix)
                Button("추가") {
                    model.customs.append(draft)
                    model.enabledServices.append(draft.serviceID)
                    model.refresh(draft.serviceID, minInterval: 0)
                    draft = CustomService()
                }
                .disabled(draft.name.isEmpty || draft.url.isEmpty || draft.valuePath.isEmpty)
            } header: {
                Text("직접 추가 (사용량 API가 있는 아무 서비스)")
            } footer: {
                Text("응답 JSON에서 숫자가 있는 위치를 점(.)으로 이어서 적어. 배열은 숫자로: data.items.0.credits")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("일반") {
                Toggle("Liquid Glass", isOn: $model.glassOn)
                Toggle("로그인 시 자동 실행", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                Text("API 키는 이 맥의 ~/Library/Application Support/NotchIsland/secrets.json 에만 저장돼 (나만 읽기 권한).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 520)
    }

    @ViewBuilder
    func serviceRow(id: String, name: String, note: String, needsKey: Bool, custom: CustomService? = nil) -> some View {
        let on = model.enabledServices.contains(id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ServiceLogo(service: id, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13, weight: .semibold))
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if on {
                    Button { model.moveService(id, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless).disabled(model.enabledServices.first == id)
                    Button { model.moveService(id, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).disabled(model.enabledServices.last == id)
                }
                if let custom {
                    Button(role: .destructive) {
                        model.customs.removeAll { $0.id == custom.id }
                        model.enabledServices.removeAll { $0 == id }
                    } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                }
                Toggle("", isOn: Binding(get: { on }, set: { _ in model.toggleService(id) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            if needsKey && on {
                SecureField("API 키", text: Binding(
                    get: { model.apiKeys[id] ?? "" },
                    set: { model.apiKeys[id] = $0 }))
                    .onSubmit { model.refresh(id, minInterval: 0) }
                    .textFieldStyle(.roundedBorder)
            }
            if id == "Claude" && on && !model.claudeConnected {
                Button("Claude 연결하기 (키체인 허용 창이 1번 떠)") { model.connectClaude() }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: 작은 부품들

struct Pill: View {
    let icon: String, label: String, color: Color
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(color)
            Text(label).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .background(.white.opacity(0.1), in: Capsule())
    }
}

struct AlbumArt: View {
    let size: CGFloat
    var url: URL? = nil
    var placeholder: some View {
        RoundedRectangle(cornerRadius: size * 0.22)
            .fill(.white.opacity(0.12))
            .overlay(Image(systemName: "music.note").font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(.white.opacity(0.6)))
    }
    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { img in img.resizable().aspectRatio(contentMode: .fill) } placeholder: { placeholder }
            } else { placeholder }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    }
}

struct Equalizer: View {
    let playing: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(.pink)
                        .frame(width: 3, height: playing ? 4 + 10 * abs(sin(t * 3 + Double(i) * 1.3)) : 4)
                }
            }
            .frame(height: 14)
        }
    }
}

// MARK: - 창 + 마우스 감지

// 섬은 키보드 초점을 절대 가져가지 않음 → 섬이 닫힌 뒤 원래 쓰던 앱에서 첫 클릭이 바로 먹힘
// (글자 입력은 별도 설정 창에서 하니까 섬은 초점이 필요 없음)
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// 초점이 없는 창이어도 첫 클릭부터 버튼이 눌리게
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: IslandPanel!
    var model: IslandModel!
    var timer: Timer?
    var screenFrame: NSRect = .zero
    let panelSize = CGSize(width: 720, height: 820)
    var lastSecond = 0
    var tickCount = 0
    var watchers: [DirWatcher] = []
    var stickyFull: CGSize = .zero     // 이번에 펼쳐진 동안 가장 컸던 풀 화면 크기

    func applicationDidFinishLaunching(_ note: Notification) {
        let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main!
        screenFrame = screen.frame

        var notch = CGSize(width: 200, height: 32)
        if screen.safeAreaInsets.top > 0,
           let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notch = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        }
        model = IslandModel(notchSize: notch)
        Log.write("launch notch=\(Int(notch.width))x\(Int(notch.height))")

        // 로그인 시 자동 실행은 사용자가 설정에서 직접 켤 때만 (묻지 않고 등록하지 않음)

        let frame = NSRect(x: screenFrame.midX - panelSize.width / 2,
                           y: screenFrame.maxY - panelSize.height,
                           width: panelSize.width, height: panelSize.height)
        panel = IslandPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        let host = ClickThroughHostingView(rootView: IslandView(model: model, onQuit: { NSApp.terminate(nil) }))
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        Log.write("window=\(panel.frame) hostSafeArea top=\(host.safeAreaInsets.top) notchX=\(Int(panelSize.width / 2 - notch.width / 2))..\(Int(panelSize.width / 2 + notch.width / 2)) notchY=0..\(Int(notch.height))")

        model.refreshUsage(force: true)

        // 실시간: 파일이 바뀌면 바로 다시 읽기
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let w = DirWatcher(path: home + "/.codex/sessions", handler: { [weak self] in
            MainActor.assumeIsolated { self?.model.refresh("ChatGPT", minInterval: 1) }
        }) { watchers.append(w) }
        if let w = DirWatcher(path: home + "/.claude/projects", latency: 2, handler: { [weak self] in
            MainActor.assumeIsolated { self?.model.refresh("Claude", minInterval: 180) }   // Claude Code 사용 중: 최대 3분에 1번
        }) { watchers.append(w) }

        if let s = debugStage {
            model.stage = s == "minimal" ? .minimal : .full
            Log.write("debug stage \(s) logos " + IslandModel.services.map { "\($0)=\(Logos.get($0) != nil)" }.joined(separator: " "))
            if s == "picker" {
                // 파일 선택 창 시험: 열고 3초 뒤 상태를 기록 (앱이 멈추지 않았는지 = 시계 갱신 횟수)
                model.pickApps()
                let before = tickCount
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self else { return }
                    let picker = NSApp.windows.first { $0 is NSOpenPanel }
                    Log.write("picker visible=\(picker?.isVisible ?? false) level=\(picker?.level.rawValue ?? -1) islandLevel=\(self.panel.level.rawValue) stage=\(self.model.stage) ticksIn3s=\(self.tickCount - before)")
                    (picker as? NSOpenPanel)?.cancel(nil)
                }
            }
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            guard let self, self.model.stage == .minimal,
                  self.islandRect(.minimal, pad: 0).contains(NSEvent.mouseLocation) else { return e }
            self.openFull()
            return e
        }
    }

    func openFull() {
        model.stage = .full
        model.refreshUsage()          // 60초 넘었으면 새로 불러옴
    }

    func islandRect(_ stage: IslandStage, pad: CGFloat) -> NSRect {
        let s = model.size(for: stage)
        return NSRect(x: screenFrame.midX - s.width / 2 - pad,
                      y: screenFrame.maxY - s.height - pad,
                      width: s.width + pad * 2, height: s.height + pad)
    }

    func tick() {
        tickCount += 1
        let m = NSEvent.mouseLocation
        let sec = Int(Date().timeIntervalSince1970)
        if sec != lastSecond {                // 화면 시계는 1초에 한 번만 갱신
            lastSecond = sec
            model.now = Date()
            // 음악: 노치가 열려 있으면 1초마다, 닫혀 있으면 3초마다
            if model.stage != .closed || sec % 3 == 0 { model.refreshMusic() }
            // 실시간: 파일 감시가 놓친 것까지 주기적으로 다시 확인
            if sec % 5 == 0  { model.refresh("ChatGPT", minInterval: 4) }    // 내 맥의 파일이라 가벼움
            if sec % 10 == 0 { model.refresh("Gemini", minInterval: 9) }     // 내 맥의 Antigravity
            if sec % 300 == 0 { model.refresh("Claude", minInterval: 290) }  // 5분마다 (자주 물으면 서버가 거절함)
            if sec % 60 == 0 {                                               // API 잔액형은 1분마다
                for s in model.visibleServices where !IslandModel.services.contains(s) {
                    model.refresh(s, minInterval: 55)
                }
            }
        }

        if debugStage != nil { panel.ignoresMouseEvents = true; return }   // 디버그: 단계 고정
        if model.stage != .full { stickyFull = .zero }     // 코드로 닫았을 때도 기억한 크기 초기화

        switch model.stage {
        case .closed:
            if islandRect(.closed, pad: 6).contains(m) { model.stage = .minimal }
        case .minimal:
            if !islandRect(.minimal, pad: 14).contains(m) { model.stage = .closed }
        case .full:
            // 편집 화면 전환 등으로 섬이 작아져도, 마우스가 "이번에 펼쳐진 동안 가장 컸던 영역" 안에 있으면 닫지 않음
            let cur = model.size(for: .full)
            stickyFull = CGSize(width: max(stickyFull.width, cur.width), height: max(stickyFull.height, cur.height))
            let r = NSRect(x: screenFrame.midX - stickyFull.width / 2 - 24,
                           y: screenFrame.maxY - stickyFull.height - 24,
                           width: stickyFull.width + 48, height: stickyFull.height + 24)
            if NSApp.modalWindow == nil, !r.contains(m) {
                model.stage = .closed
                model.editing = false
                stickyFull = .zero
                // 혹시 이 앱이 앞으로 나와 있으면(설정·파일 창 없이) 원래 앱에 초점을 돌려줌
                let otherWindowOpen = NSApp.windows.contains { $0.isVisible && $0 !== panel && $0.canBecomeKey }
                if NSApp.isActive && !otherWindowOpen { NSApp.deactivate() }
            }
        }
        panel.ignoresMouseEvents = (model.stage == .closed)
    }
}

@main
struct NotchIslandMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

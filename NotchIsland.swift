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
import IOKit.ps
import IOKit.hid
import CoreBluetooth
import WebKit
import Network
import IOBluetooth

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
    var needsLogin: Bool?        // Claude Code가 로그아웃됨 → "로그인" 버튼을 보여줌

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
    .init(id: "Obsidian",    name: "Obsidian",    kind: .local,  note: "지금 쓰는 보관함의 노트 연결 그림 (보관함 폴더 허용 창이 뜰 수 있음)"),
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

/// 맥이 "진짜로" 깨어 있는지. 잠든 맥도 1분마다 5초쯤 몰래 깨서(다크 웨이크) 타이머가 돌기 때문에 따로 확인한다.
enum MacAwake {
    static var asleep = false
    static var wokeAt = Date.distantPast
    static func willSleep() { asleep = true }
    static func didWake() { asleep = false; wokeAt = Date() }
    /// 화면이 켜져 있고, 깬 지 15초가 지났을 때만 true (깬 직후엔 인터넷이 아직 안 붙어 있음)
    static var ready: Bool {
        let d = CGMainDisplayID()
        return !asleep && d != kCGNullDirectDisplay && CGDisplayIsAsleep(d) == 0
            && Date().timeIntervalSince(wokeAt) > 15
    }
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
    static var loggedOut = false           // Claude Code가 로그아웃돼서 키체인의 토큰이 비어 있음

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
        // 로그아웃하면 항목은 남고 토큰만 빈 글자가 된다 → CLI로 갱신해도 소용없으니 다시 로그인 안내
        loggedOut = token.isEmpty
        if loggedOut { Log.write("claude logged out (empty token)"); return nil }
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

    // 갱신하면 서버가 옛 토큰을 버리고 새 토큰을 준다. 그 사이에 맥이 잠들거나 CLI를 끄면 새 토큰을 못 받아서
    // Claude Code가 통째로 로그아웃되는 것으로 보인다 (2026-12-17 기록: 잠들기 시작한 2초 뒤 갱신 → 1분 뒤 토큰이 비워짐).
    // 그래서 맥이 깨어 있을 때만 부르고, 도는 동안 자동 잠자기를 막고, 오래 걸려도 바로 끄지 않는다.
    static var cliProcess: Process?
    static var cliStarted = Date.distantPast
    static func refreshViaCLI() -> Bool {
        if let old = cliProcess, old.isRunning {
            if Date().timeIntervalSince(cliStarted) < 1200 { return false }      // 아직 도는 중이면 기다림 (새로고침 버튼도)
            old.terminate(); Log.write("claude cli stuck, ended")
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Claude 토큰 갱신")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        guard let bin = cliPath() else { Log.write("claude cli not found"); return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-p", "--model", "haiku", "reply with: ok"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory     // 프로젝트 설정을 안 읽게
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run() } catch { Log.write("claude cli run error"); return false }
        cliProcess = p; cliStarted = Date()
        let deadline = ProcessInfo.processInfo.systemUptime + 90      // 잠든 시간은 빼고 셈
        while p.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if p.isRunning { Log.write("claude cli slow (left running)"); return false }
        Log.write("claude cli refresh exit \(p.terminationStatus)")
        return p.terminationStatus == 0
    }

    static func cliPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.local/bin/claude", home + "/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // 노치의 "로그인" 버튼: 터미널 대신 이 앱이 `claude auth login`을 실행한다.
    // CLI가 브라우저에 승인 화면을 열고, 승인하면 스스로 키체인에 저장한 뒤 끝난다. (최대 5분 기다림)
    static var loginProcess: Process?
    static func login() -> Bool {
        guard let bin = cliPath() else { Log.write("claude cli not found"); return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["auth", "login"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        p.standardInput = Pipe()                  // 열어 둔 채로 (CLI가 "코드 붙여넣기"를 기다리며 살아 있게)
        p.standardOutput = FileHandle.nullDevice  // 출력에 로그인 주소가 있어서 읽지도 기록하지도 않음
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { Log.write("claude login run error"); return false }
        loginProcess = p
        Log.write("claude login started")
        let deadline = Date().addingTimeInterval(300)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if p.isRunning { p.terminate(); Log.write("claude login timeout"); return false }
        Log.write("claude login exit \(p.terminationStatus)")
        if p.terminationStatus == 0 { cred = nil; loggedOut = false; lastCLIRefresh = .distantPast }
        return p.terminationStatus == 0
    }
    static func cancelLogin() {
        if let p = loginProcess, p.isRunning { p.terminate(); Log.write("claude login cancelled") }
    }

    static func fetch(manual: Bool = false) async -> AIUsage {
        var u = AIUsage(service: "Claude")
        var loaded = loadCred(manual: manual)
        if let c = loaded, let exp = c.expires, exp < Date().addingTimeInterval(180), !MacAwake.ready {
            if exp < Date() {
                cred = nil
                u.error = "잠시 뒤 자동 갱신"; Log.write("claude refresh deferred (mac asleep)"); return u
            }
        } else if let c = loaded, let exp = c.expires, exp < Date().addingTimeInterval(180),
           manual || Date().timeIntervalSince(lastCLIRefresh) > 1200 {
            lastCLIRefresh = Date()
            if refreshViaCLI() { cred = nil; loaded = loadCred(manual: true) }
        }
        guard let c = loaded else {
            u.error = keychainBlocked ? "키체인 거부됨 · 새로고침으로 다시 시도"
                    : loggedOut ? "로그아웃됨" : "토큰 만료 · Claude Code 한 번 실행"
            if loggedOut && !keychainBlocked { u.needsLogin = true }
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

/// 노치 카드에 그릴 그래프: 연결 많은 노트(중심)와 그 주변 노트 몇 개
struct NoteGraph: Equatable, Sendable {
    struct Node: Equatable, Sendable {
        var x, y: Double         // 0~1
        var radius: Double
        var main: Bool           // 보라색으로 그릴 가장 큰 중심 노트
    }
    var nodes: [Node]
    var edges: [[Int]]
}

/// Obsidian은 그래프 뷰를 밖으로 내주지 않아서, 보관함의 .md 파일에 적힌 [[링크]]를 읽어 직접 그린다.
/// 노트 내용은 어디에도 보내거나 기록하지 않음
enum ObsidianGraph {
    struct Output: Sendable { var signature: Int?; var graph: NoteGraph?; var error: String?; var galaxy: NoteGalaxy? }
    private static let maxNotes = 5000, maxBytes = 2_000_000

    /// 열려 있는 보관함, 없으면 마지막에 쓴 보관함
    static func vault() -> URL? {
        let f = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
        guard let d = try? Data(contentsOf: f),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let vaults = (j["vaults"] as? [String: [String: Any]])?.values else { return nil }
        let best = vaults.max { a, b in
            let ao = a["open"] as? Bool ?? false, bo = b["open"] as? Bool ?? false
            return ao != bo ? bo : (num(a["ts"]) ?? 0) < (num(b["ts"]) ?? 0)
        }
        return (best?["path"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// 노트가 그대로면(파일 목록·수정 시각이 같으면) graph 없이 같은 signature만 돌려줌
    static func fetch(known: Int?) -> Output {
        guard let root = vault() else { return Output(error: "Obsidian 보관함 없음") }
        let fm = FileManager.default
        do { _ = try fm.contentsOfDirectory(atPath: root.path) }
        catch { return Output(error: "보관함을 읽을 수 없음 · 시스템 설정 > 파일 및 폴더에서 허용") }

        // 1) 노트 목록 (숨김 폴더·바로가기(심볼릭 링크)·아직 안 내려받은 iCloud 파일은 건너뜀)
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return Output(error: "보관함을 읽을 수 없음") }
        var files: [(rel: String, url: URL)] = []
        var hasher = Hasher(); hasher.combine(root.path)
        let prefix = root.resolvingSymlinksInPath().path + "/"
        for case let u as URL in walk {
            if u.lastPathComponent == "node_modules" { walk.skipDescendants(); continue }
            guard u.pathExtension.lowercased() == "md", let v = try? u.resourceValues(forKeys: Set(keys)),
                  v.isRegularFile == true, (v.fileSize ?? 0) < maxBytes else { continue }
            var st = stat()
            guard lstat(u.path, &st) == 0, st.st_flags & 0x4000_0000 == 0 else { continue }   // SF_DATALESS
            let p = u.resolvingSymlinksInPath().path
            files.append((p.hasPrefix(prefix) ? String(p.dropFirst(prefix.count)) : p, u))
            if files.count >= maxNotes { break }
        }
        files.sort { $0.rel < $1.rel }
        for f in files {
            hasher.combine(f.rel)
            hasher.combine((try? f.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        }
        let plugin = GalaxyPlugin.find(in: root)          // 은하 플러그인을 켜고 끄거나 설정을 바꿔도 다시 그림
        hasher.combine(plugin?.code); hasher.combine(plugin?.state)
        let sig = hasher.finalize()
        if sig == known { return Output(signature: sig) }

        // 2) [[링크]] 읽기
        func stem(_ s: String) -> String {
            var n = (s.split(separator: "/").last.map(String.init) ?? s).precomposedStringWithCanonicalMapping.lowercased()
            if n.hasSuffix(".md") { n.removeLast(3) }
            return n.trimmingCharacters(in: .whitespaces)
        }
        var byName: [String: [Int]] = [:]
        for (i, f) in files.enumerated() { byName[stem(f.rel), default: []].append(i) }
        // 이름이 같은 노트가 여러 개면: 링크에 적힌 폴더까지 맞는 것 → 같은 폴더의 것 → 경로가 가장 짧은 것
        func resolve(_ target: String, from i: Int) -> Int? {
            guard let c = byName[stem(target)] else { return nil }
            if c.count == 1 { return c[0] }
            func dir(_ s: String) -> String { (s as NSString).deletingLastPathComponent.precomposedStringWithCanonicalMapping.lowercased() }
            let want = dir(target)
            if !want.isEmpty, let j = c.first(where: { dir(files[$0].rel) == want || dir(files[$0].rel).hasSuffix("/" + want) }) { return j }
            if let j = c.first(where: { dir(files[$0].rel) == dir(files[i].rel) }) { return j }
            return c.min { files[$0].rel.count < files[$1].rel.count }
        }
        var adj = [Set<Int>](repeating: [], count: files.count)
        for (i, f) in files.enumerated() {
            guard let d = try? Data(contentsOf: f.url) else { continue }
            for target in links(in: d) {
                guard let j = resolve(target, from: i), j != i else { continue }
                adj[i].insert(j); adj[j].insert(i)
            }
        }
        let galaxy = plugin.flatMap { $0.galaxy(paths: files.map(\.rel), adj: adj) }
        // 노트 대부분을 모아 둔 목차 노트는 뺌 (넣으면 전부 한 덩어리로 뭉쳐 보임)
        if files.count >= 50 {
            for i in adj.indices where adj[i].count * 2 > files.count {
                for j in adj[i] { adj[j].remove(i) }
                adj[i] = []
            }
        }

        // 3) 그릴 노트 고르기: 중심 24개 + 큰 중심 14개의 주변 노트 2~9개씩
        let rank = adj.indices.filter { !adj[$0].isEmpty }.sorted { (adj[$1].count, $0) < (adj[$0].count, $1) }
        let hubs = Array(rank.prefix(24))
        guard hubs.count > 1 else { return Output(signature: sig, error: "서로 연결된 노트가 아직 없음", galaxy: galaxy) }
        var pick = hubs, seen = Set(hubs)
        for h in hubs.prefix(14) {
            let near = adj[h].filter { !seen.contains($0) }
                .sorted { (stem(files[$0].rel), $0) < (stem(files[$1].rel), $1) }
                .prefix(max(2, min(9, adj[h].count / 9)))
            pick += near; seen.formUnion(near)
        }
        var edges: [[Int]] = []
        for a in pick.indices { for b in pick.indices where b > a && adj[pick[a]].contains(pick[b]) { edges.append([a, b]) } }

        // 4) 자리 잡기
        let pos = layout(names: pick.map { files[$0].rel }, edges: edges, vault: root.path)
        let xs = pos.map { $0[0] }, ys = pos.map { $0[1] }
        let x0 = xs.min()!, y0 = ys.min()!, w = max(xs.max()! - x0, 0.01), h = max(ys.max()! - y0, 0.01)
        let nodes = pick.indices.map { i in
            NoteGraph.Node(x: (pos[i][0] - x0) / w, y: (pos[i][1] - y0) / h,
                           radius: i < hubs.count ? (1.8 + Double(adj[pick[i]].count).squareRoot() * 0.42) * 0.3 : 0.77,
                           main: i < 8)
        }
        return Output(signature: sig, graph: NoteGraph(nodes: nodes, edges: edges), galaxy: galaxy)
    }

    /// "[[노트#제목|보일 이름]]"에서 노트 이름만
    private static func links(in d: Data) -> [String] {
        let open = Data("[[".utf8), close = Data("]]".utf8)
        var out: [String] = [], at = d.startIndex
        while let a = d.range(of: open, in: at..<d.endIndex) {
            let limit = min(a.upperBound + 400, d.endIndex)
            guard let b = d.range(of: close, in: a.upperBound..<limit) else { at = a.upperBound; continue }
            if let s = String(data: d[a.upperBound..<b.lowerBound], encoding: .utf8),
               let name = s.split(whereSeparator: { "|#\\".contains($0) }).first { out.append(String(name)) }
            at = b.upperBound
        }
        return out
    }

    // 점 위치를 저장해 두고 다시 씀: 노트가 하나 늘었다고 그림 전체가 뒤섞이지 않게
    private struct Saved: Codable { var vault: String; var pos: [String: [Double]] }
    static let savedURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NotchIsland/obsidian-graph.json")

    private static func layout(names: [String], edges: [[Int]], vault: String) -> [[Double]] {
        let W = 196.0, H = 86.0, k = 19.0
        var old: [String: [Double]] = [:]
        if let d = try? Data(contentsOf: savedURL), let s = try? JSONDecoder().decode(Saved.self, from: d), s.vault == vault {
            old = s.pos.filter { $0.value.count == 2 }
        }
        var seed: UInt64 = 7       // 늘 같은 순서의 난수 → 같은 노트면 같은 그림
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        let kept = names.filter { old[$0] != nil }.count
        let fresh = kept * 10 < names.count * 7        // 저장된 자리가 70%가 안 되면 처음부터
        var p = names.map { n -> [Double] in (fresh ? nil : old[n]) ?? [rnd() * W, rnd() * H] }
        if !fresh {      // 새 노트는 이어진 노트 옆에서 시작
            for i in names.indices where old[names[i]] == nil {
                if let e = edges.first(where: { $0.contains(i) && old[names[$0[0] == i ? $0[1] : $0[0]]] != nil }) {
                    let q = p[e[0] == i ? e[1] : e[0]]
                    p[i] = [q[0] + rnd() * 16 - 8, q[1] + rnd() * 16 - 8]
                }
            }
        }
        // 새 점은 기존 그림의 테두리 안에만 둠 (하나만 멀리 튀면 나머지 그림이 눌려 보임)
        let keptPos = names.compactMap { old[$0] }
        let lo = [0, 1].map { a in keptPos.map { $0[a] }.min() ?? 0 }, hi = [0, 1].map { a in keptPos.map { $0[a] }.max() ?? 0 }
        let steps = fresh ? 500 : 60
        if fresh || kept < names.count {
            for it in 0..<steps {
                var d = [[Double]](repeating: [0, 0], count: p.count)
                let t = (fresh ? 14.0 : 1.5) * (1 - Double(it) / Double(steps)) + (fresh ? 0.2 : 0)
                for i in p.indices { for j in 0..<i {
                    let dx = p[i][0] - p[j][0], dy = p[i][1] - p[j][1], r = (dx * dx + dy * dy).squareRoot() + 0.01
                    let f = k * k / r / r
                    d[i][0] += dx * f; d[i][1] += dy * f; d[j][0] -= dx * f; d[j][1] -= dy * f
                } }
                for e in edges {
                    let a = e[0], b = e[1], dx = p[a][0] - p[b][0], dy = p[a][1] - p[b][1]
                    let f = (dx * dx + dy * dy).squareRoot() / k * 0.55
                    d[a][0] -= dx * f; d[a][1] -= dy * f; d[b][0] += dx * f; d[b][1] += dy * f
                }
                for i in p.indices where fresh || old[names[i]] == nil {      // 있던 점은 그 자리에
                    let l = (d[i][0] * d[i][0] + d[i][1] * d[i][1]).squareRoot() + 0.01, m = min(l, t)
                    p[i][0] += d[i][0] / l * m; p[i][1] += d[i][1] / l * m
                    if !fresh { for a in 0...1 { p[i][a] = min(max(p[i][a], lo[a]), hi[a]) } }
                }
            }
            let saved = Saved(vault: vault, pos: Dictionary(zip(names, p), uniquingKeysWith: { a, _ in a }))
            try? FileManager.default.createDirectory(at: savedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(saved) {
                try? data.write(to: savedURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: savedURL.path)
            }
        }
        return p
    }
}

/// 카드 안에서 돌릴 은하 (플러그인 코드 + 노트 목록 + 저장된 설정을 합친 스크립트)
struct NoteGalaxy: Equatable, Sendable { var script: String }

/// 보관함에 "은하 그래프" 플러그인이 켜져 있으면 그 코드를 그대로 카드에서 돌림 → Obsidian과 같은 은하가 보임.
/// 플러그인 파일은 읽기만 하고 고치지 않음
struct GalaxyPlugin {
    static let id = "jannvier-eunha-graph"
    var code: String
    var state: String          // data.json (각도·색·밝기 등)

    static func find(in vault: URL) -> GalaxyPlugin? {
        let conf = vault.appendingPathComponent(".obsidian"), dir = conf.appendingPathComponent("plugins/\(id)")
        guard let d = try? Data(contentsOf: conf.appendingPathComponent("community-plugins.json")),
              let on = try? JSONSerialization.jsonObject(with: d) as? [String], on.contains(id),
              let code = try? String(contentsOf: dir.appendingPathComponent("main.js"), encoding: .utf8),
              code.contains("function createGalaxy("), code.contains("function collect(") else { return nil }
        var state = "{}"
        if let d = try? Data(contentsOf: dir.appendingPathComponent("data.json")),
           (try? JSONSerialization.jsonObject(with: d)) is [String: Any], let s = String(data: d, encoding: .utf8) { state = s }
        return GalaxyPlugin(code: code, state: state)
    }

    /// 플러그인의 collect()가 Obsidian에서 받는 것과 같은 모양으로 노트와 연결을 넘김 → 별 자리와 색도 같아짐
    func galaxy(paths: [String], adj: [Set<Int>]) -> NoteGalaxy? {
        let links = adj.indices.map { i in adj[i].filter { $0 > i }.sorted() }
        guard let p = try? JSONSerialization.data(withJSONObject: paths), let l = try? JSONSerialization.data(withJSONObject: links)
        else { return nil }
        return NoteGalaxy(script: """
        window.onerror=(m,u,l)=>window.webkit.messageHandlers.galaxy.postMessage('fail '+m+' line '+l);
        (()=>{let last=0;const raf=window.requestAnimationFrame.bind(window);        // 초당 30장까지만 그려서 가볍게
        window.requestAnimationFrame=f=>raf(function g(t){if(t!==last&&t-last<30)return raf(g);last=t;f(t)})})();
        var module={exports:{}},require=()=>({Plugin:class{},ItemView:class{},WorkspaceLeaf:class{},Notice:class{},debounce:f=>f});
        \(code)
        ;(()=>{const say=m=>window.webkit.messageHandlers.galaxy.postMessage(m);try{
        const P=\(String(decoding: p, as: UTF8.self)),L=\(String(decoding: l, as: UTF8.self)),R={};
        P.forEach((a,i)=>{R[a]={};L[i].forEach(j=>R[a][P[j]]=1)});
        const files=P.map(path=>({path,basename:path.split('/').pop().replace(/\\.md$/i,'')}));
        const state=\(state);if(matchMedia('(prefers-reduced-motion: reduce)').matches)state.motion='still';
        const root=document.getElementById('g');
        createGalaxy(root,{notes:collect({vault:{getMarkdownFiles:()=>files},metadataCache:{resolvedLinks:R}}),state});
        const no=root.querySelector('.ng-no');if(no&&!no.hidden)throw Error('webgl2');
        requestAnimationFrame(()=>requestAnimationFrame(()=>say('ready '+files.length)));
        }catch(e){say('fail '+e)}})();
        """)
    }
}

/// API 키와 직접 추가 서비스를 맥 키체인에 암호화해서 보관 (항목 하나에 모아서 허용 창도 한 번만 뜨게).
/// /usr/bin/security를 거치면 다른 프로그램도 같은 길로 읽을 수 있어서, 이 앱이 직접 읽고 씀.
/// 정식 서명이 없는 앱이라 업데이트한 뒤에는 맥이 허용을 다시 물을 수 있음
enum SecretStore {
    struct Secrets: Codable, Equatable { var apiKeys: [String: String] = [:]; var customs: [CustomService] = [] }
    enum Loaded: Equatable { case ok(Secrets), blocked }      // blocked: 허용이 거부됐거나 읽지 못함 → 덮어쓰면 안 됨
    static var service = "NotchIsland API Keys"
    static let queue = DispatchQueue(label: "secret.store")     // 저장 순서가 섞이지 않게 한 줄로
    /// v0.5.8까지 쓰던 파일
    static var legacyURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NotchIsland/secrets.json")

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "secrets"]
    }

    static func read() -> Loaded {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return .ok(Secrets()) }
        guard st == errSecSuccess, let d = out as? Data, let s = try? JSONDecoder().decode(Secrets.self, from: d) else {
            Log.write("secrets read failed \(st)"); return .blocked
        }
        return .ok(s)
    }

    @discardableResult static func write(_ s: Secrets) -> Bool {
        if s == Secrets() {
            let st = SecItemDelete(query as CFDictionary)
            return st == errSecSuccess || st == errSecItemNotFound
        }
        guard let d = try? JSONEncoder().encode(s) else { return false }
        var st = SecItemUpdate(query as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        if st == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = d
            q[kSecAttrLabel as String] = service
            st = SecItemAdd(q as CFDictionary, nil)
        }
        if st != errSecSuccess { Log.write("secrets write failed \(st)") }
        return st == errSecSuccess
    }

    /// 예전 파일을 못 읽거나 못 지워서 암호화 안 된 채 남아 있음 → 설정 화면에서 알림
    static var legacyLeft: Bool { FileManager.default.fileExists(atPath: legacyURL.path) }
    static var migratedKey = "secretsMigratedFileDate"

    /// 키체인을 읽음. 예전 파일이 남아 있으면 키체인으로 옮기고, 다시 읽어 같을 때만 파일을 지움
    static func load() -> Loaded {
        guard case .ok(var s) = read() else { return .blocked }
        guard legacyLeft else { return .ok(s) }
        // URL은 날짜를 기억해 둔 옛 값으로 줄 수 있어서 파일에서 바로 읽음. 못 읽으면 0 → 안 옮긴 것으로 봄
        let date = ((try? FileManager.default.attributesOfItem(atPath: legacyURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        // 이미 옮겼는데 지우지만 못한 파일이면 다시 합치지 않음 (그 뒤에 바꾼 키를 옛 값으로 되돌리지 않게)
        if date == 0 || UserDefaults.standard.double(forKey: migratedKey) != date {
            guard let d = try? Data(contentsOf: legacyURL), let old = try? JSONDecoder().decode(Secrets.self, from: d) else {
                Log.write("secrets legacy file unreadable (kept)"); return .ok(s)
            }
            s.apiKeys.merge(old.apiKeys) { _, file in file }
            for c in old.customs where !s.customs.contains(where: { $0.id == c.id }) { s.customs.append(c) }
            // 못 옮겼으면 여기서 멈춤. 파일은 그대로 둠
            guard write(s), read() == .ok(s) else { return .blocked }
            UserDefaults.standard.set(date, forKey: migratedKey)
            Log.write("secrets moved to keychain")
        }
        do { try FileManager.default.removeItem(at: legacyURL) } catch { Log.write("secrets legacy file not removed") }
        return .ok(s)
    }
}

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
        guard !k.isEmpty else { u.error = "설정에서 API 키를 넣어 주세요"; return u }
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
        guard !s.url.isEmpty, !s.valuePath.isEmpty else { u.error = "설정에서 주소와 값 위치를 넣어 주세요"; return u }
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

// MARK: - 배터리
// 맥 본체: IOKit 전원 정보
// 블루투스 기기: system_profiler가 주는 연결된 기기 정보 (에어팟은 왼쪽·오른쪽·케이스, 헤드폰은 본체)
//   → 연결돼 있고 배터리를 알려주는 기기만 보인다. 연결이 끊기면 자동으로 사라짐

struct BatteryPart: Equatable, Hashable {
    let label: String      // "L", "R", "케이스", "" (본체 하나뿐이면 빈 글자)
    let percent: Int
}

/// 배터리 위젯에 놓는 순서의 단위 (사용자가 편집 화면에서 바꿀 수 있음)
enum BatteryGroup: String, CaseIterable, Codable {
    case mac, phone, tablet, audio, mouse, keyboard, other
    static let defaultOrder: [BatteryGroup] = [.mac, .phone, .tablet, .audio, .mouse, .keyboard]   // other는 항상 맨 뒤
    var title: String {
        switch self {
        case .mac: return "맥"
        case .phone: return "아이폰"
        case .tablet: return "아이패드"
        case .audio: return "에어팟·헤드폰"
        case .mouse: return "마우스"
        case .keyboard: return "키보드"
        case .other: return "기타"
        }
    }
    var icon: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .phone: return "iphone"
        case .tablet: return "ipad"
        case .audio: return "airpods"
        case .mouse: return "computermouse"
        case .keyboard: return "keyboard"
        case .other: return "dot.radiowaves.left.and.right"
        }
    }
}

struct BatteryDevice: Identifiable, Equatable {
    enum Kind: Equatable { case mac, airpods, headphones, mouse, keyboard, phone, tablet, other }
    let id: String         // 기기 이름
    let kind: Kind
    let parts: [BatteryPart]
    var charging = false   // 실제로 충전 중
    var pluggedIn = false  // 전원에 연결됨 (가득 차서 충전을 멈춘 상태 포함)

    var name: String { id }
    var lowest: Int { parts.map(\.percent).min() ?? 0 }
    var powered: Bool { charging || pluggedIn }    // 충전(번개·플러그) 표시를 할지
    /// 고리에 쓸 값: 에어팟은 케이스를 빼고 이어폰 쪽에서 낮은 값
    var ringPercent: Int { (parts.filter { $0.label != "케이스" }.map(\.percent).min()) ?? lowest }
    var isLow: Bool { !powered && ringPercent <= 20 }
    var group: BatteryGroup {
        switch kind {
        case .mac: return .mac
        case .phone: return .phone
        case .tablet: return .tablet
        case .airpods, .headphones: return .audio
        case .mouse: return .mouse
        case .keyboard: return .keyboard
        case .other: return .other
        }
    }
    /// 마우스를 올리면 보이는 설명 (위젯에는 글자를 안 씀)
    var tooltip: String {
        let pcts = parts.map { $0.label.isEmpty ? "\($0.percent)%" : "\($0.label) \($0.percent)%" }.joined(separator: ", ")
        return "\(name) \(pcts)" + (charging ? " (충전 중)" : pluggedIn ? " (전원 연결됨)" : "")
    }
    var symbol: String {
        switch kind {
        case .mac:        return "laptopcomputer"
        case .airpods:    return name.localizedCaseInsensitiveContains("pro") ? "airpods.pro" : "airpods"
        case .headphones: return "headphones"
        case .mouse:      return "computermouse"
        case .keyboard:   return "keyboard"
        case .phone:      return "iphone"
        case .tablet:     return "ipad"
        case .other:      return "dot.radiowaves.left.and.right"
        }
    }
}

enum BatteryReader {
    /// devices: 배터리를 아는 기기 · paired: 이 맥과 짝지어진 모든 블루투스 기기 이름과 종류 (근처 기기 읽기에서 씀)
    /// wired: 이 맥에 케이블(USB)로 꽂혀 있는 아이폰·아이패드 종류
    static func read() -> (devices: [BatteryDevice], paired: [String: BatteryDevice.Kind], wired: Set<BatteryDevice.Kind>) {
        var list: [BatteryDevice] = []
        if let mac = readMac() { list.append(mac) }
        let bt = readBluetooth()
        return (list + bt.devices, bt.paired, wiredApple())
    }

    // 아이폰·아이패드는 블루투스로 남은 양(%)만 알려주고 충전 중인지는 안 알려준다.
    // 그래도 이 맥에 케이블로 꽂혀 있으면 맥이 전기를 주고 있는 것이므로, USB 목록을 보고 "전원 연결됨"으로 표시한다.
    // (벽 충전기에 꽂은 건 맥이 알 방법이 없음)
    static func wiredApple() -> Set<BatteryDevice.Kind> {
        var out = Set<BatteryDevice.Kind>()
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while true {
            let dev = IOIteratorNext(it)
            if dev == 0 { break }
            let name = IORegistryEntryCreateCFProperty(dev, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String ?? ""
            IOObjectRelease(dev)
            if name.hasPrefix("iPhone") { out.insert(.phone) } else if name.hasPrefix("iPad") { out.insert(.tablet) }
        }
        return out
    }

    static func readMac() -> BatteryDevice? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for s in sources {
            guard let d = IOPSGetPowerSourceDescription(info, s)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let pct = Int((Double(cur) / Double(max) * 100).rounded())
            let charging = (d[kIOPSIsChargingKey] as? Bool) ?? false
            let plugged = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            return BatteryDevice(id: "MacBook", kind: .mac, parts: [BatteryPart(label: "", percent: pct)],
                                 charging: charging, pluggedIn: plugged)
        }
        return nil
    }

    static func readBluetooth() -> (devices: [BatteryDevice], paired: [String: BatteryDevice.Kind]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPBluetoothDataType", "-json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { Log.write("battery: system_profiler failed \(error.localizedDescription)"); return ([], [:]) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ctrl = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return ([], [:]) }
        let connected = ctrl["device_connected"] as? [[String: Any]] ?? []

        func kindOf(_ name: String, _ info: [String: Any]) -> BatteryDevice.Kind {
            let minor = (info["device_minorType"] as? String ?? "").lowercased()
            return (name.localizedCaseInsensitiveContains("airpods") || info["device_serialNumberLeft"] != nil) ? .airpods
                : (minor.contains("head") || minor.contains("audio")) ? .headphones : .other
        }
        var paired: [String: BatteryDevice.Kind] = [:]
        for entry in connected + (ctrl["device_not_connected"] as? [[String: Any]] ?? []) {
            for (name, value) in entry { paired[name] = kindOf(name, value as? [String: Any] ?? [:]) }
        }

        var list: [BatteryDevice] = []
        for entry in connected {
            for (name, value) in entry {
                guard let info = value as? [String: Any] else { continue }
                // 키 이름 예: device_batteryLevelLeft / Right / Case / Main, 값 예: "85%"
                var parts: [BatteryPart] = []
                for (k, v) in info where k.hasPrefix("device_batteryLevel") {
                    guard let pct = Int(String(describing: v).filter(\.isNumber)) else { continue }
                    let suffix = String(k.dropFirst("device_batteryLevel".count))
                    let label: String
                    switch suffix {
                    case "Left":  label = "L"
                    case "Right": label = "R"
                    case "Case":  label = "케이스"
                    default:      label = ""
                    }
                    parts.append(BatteryPart(label: label, percent: pct))
                }
                guard !parts.isEmpty else { continue }          // 배터리를 안 알려주는 기기(아이폰 등)는 숨김
                let order = ["L": 0, "R": 1, "": 2, "케이스": 3]
                parts.sort { (order[$0.label] ?? 9) < (order[$1.label] ?? 9) }
                list.append(BatteryDevice(id: name, kind: kindOf(name, info), parts: parts))
            }
        }
        return (list.sorted { $0.name < $1.name }, paired)
    }
}

// MARK: - 근처 기기 배터리 (블루투스 저전력, 표준 배터리 서비스)
// 아이폰·아이패드·일부 헤드폰(예: Beoplay HX)은 블루투스 저전력(BLE)의 표준 배터리 서비스(0x180F)로 남은 양을 알려준다.
//   1분마다 6초 동안 주변을 훑어서, 이 맥과 짝지어진 기기(이름이 system_profiler 목록에 있는 것)에만 잠깐 접속해 읽고 바로 끊는다
//   → 남의 기기에는 접속하지 않음. 에어팟은 system_profiler가 왼쪽·오른쪽·케이스를 따로 주니까 여기서는 건너뜀
// 처음 한 번 "블루투스 사용" 허용 창이 뜬다 (Info.plist의 NSBluetoothAlwaysUsageDescription)

final class NearbyBatteryReader: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var onUpdate: (([BatteryDevice]) -> Void)?           // 전용 줄에서 불림
    var onWillConnect: ((String) -> Void)?               // 배터리를 읽으려고 접속하기 직전 (전용 줄에서 불림)

    private let q = DispatchQueue(label: "notchisland.ble")
    private var cm: CBCentralManager?
    private var paired: [String: BatteryDevice.Kind] = [:]
    private var results: [String: (device: BatteryDevice, at: Date)] = [:]
    private var busy: [UUID: (p: CBPeripheral, pct: Int?, model: String?)] = [:]
    private var doneThisRound = Set<UUID>()
    private var scanning = false

    private let batteryService = CBUUID(string: "180F"), batteryLevel = CBUUID(string: "2A19")
    private let infoService = CBUUID(string: "180A"), modelNumber = CBUUID(string: "2A24")

    /// 한 바퀴 읽기 (부르는 쪽에서 1분 간격을 맞춤)
    func refresh(paired names: [String: BatteryDevice.Kind]) {
        q.async { [self] in
            paired = names.filter { $0.value != .airpods }
            guard let cm else { cm = CBCentralManager(delegate: self, queue: q); return }   // 켜지면 didUpdateState에서 시작
            startRound(cm)
        }
    }

    private func startRound(_ cm: CBCentralManager) {
        guard cm.state == .poweredOn, !scanning, !paired.isEmpty else { publish(); return }
        doneThisRound = []
        // 이미 맥에 붙어 있는 기기 (아이폰 등)
        for p in cm.retrieveConnectedPeripherals(withServices: [batteryService]) { consider(p, connectable: true) }
        scanning = true
        cm.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        q.asyncAfter(deadline: .now() + 6) { [self] in
            cm.stopScan(); scanning = false
            q.asyncAfter(deadline: .now() + 8) { [self] in        // 응답 없는 접속은 정리
                for (_, b) in busy { cm.cancelPeripheralConnection(b.p) }
                busy = [:]
                publish()
            }
        }
    }

    private func consider(_ p: CBPeripheral, connectable: Bool) {
        guard connectable, let name = p.name, paired[name] != nil,
              busy[p.identifier] == nil, !doneThisRound.contains(p.identifier), let cm else { return }
        doneThisRound.insert(p.identifier)
        busy[p.identifier] = (p, nil, nil)
        p.delegate = self
        onWillConnect?(name)
        cm.connect(p)
    }

    private func finish(_ p: CBPeripheral) {
        guard let b = busy.removeValue(forKey: p.identifier) else { return }
        cm?.cancelPeripheralConnection(p)
        guard let pct = b.pct, let name = p.name else { return }
        let model = b.model ?? ""
        let kind: BatteryDevice.Kind = model.hasPrefix("iPhone") ? .phone
            : model.hasPrefix("iPad") ? .tablet
            : paired[name] ?? .other
        results[name] = (BatteryDevice(id: name, kind: kind, parts: [BatteryPart(label: "", percent: pct)]), Date())
        publish()
    }

    private func publish() {
        results = results.filter { Date().timeIntervalSince($0.value.at) < 600 }   // 10분 넘게 못 읽으면 멀어진 것으로 보고 숨김
        onUpdate?(results.values.map(\.device).sorted { $0.name < $1.name })
    }

    // CoreBluetooth 알림
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        Log.write("battery: bluetooth state \(c.state.rawValue) auth \(CBCentralManager.authorization.rawValue)")
        if c.state == .poweredOn { startRound(c) } else { results = [:]; busy = [:]; scanning = false; publish() }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        consider(p, connectable: (ad[CBAdvertisementDataIsConnectable] as? Bool) ?? false)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([batteryService, infoService])
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        busy[p.identifier] = nil
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let services = p.services ?? []
        guard services.contains(where: { $0.uuid == batteryService }) else { finish(p); return }
        for s in services { p.discoverCharacteristics(s.uuid == batteryService ? [batteryLevel] : [modelNumber], for: s) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let chars = s.characteristics ?? []
        if s.uuid == batteryService && chars.isEmpty { finish(p); return }
        if s.uuid == infoService && chars.isEmpty { busy[p.identifier]?.model = "" }
        for ch in chars { p.readValue(for: ch) }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard busy[p.identifier] != nil else { return }
        let v = ch.value ?? Data()
        if ch.uuid == batteryLevel {
            guard error == nil, let b = v.first, b <= 100 else { finish(p); return }
            busy[p.identifier]?.pct = Int(b)
        } else if ch.uuid == modelNumber {
            busy[p.identifier]?.model = String(decoding: v, as: UTF8.self)
        }
        // 배터리와 모델 번호(없으면 빈 글자)를 다 받으면 끝
        if let b = busy[p.identifier], b.pct != nil, b.model != nil || !(p.services ?? []).contains(where: { $0.uuid == infoService }) { finish(p) }
    }
}

// MARK: - 로지텍 무선 동글 (Bolt · Unifying) 기기 배터리
// 동글로 연결된 마우스·키보드는 맥 블루투스를 거치지 않아서, 로지텍 통신 방식(HID++ 2.0)으로 직접 물어본다.
//   동글의 HID++ 창구(사용 페이지 0xFF00, 20바이트 보고서)로 칸 1~6번에 차례로 질문
//   이름: 기능 0x0005 · 배터리: 기능 0x1004(통합 배터리), 없으면 0x1000
// 응답이 늦는 기기(절전 중)는 2초까지 기다리고, 그래도 없으면 마지막 값을 잠깐 유지

final class LogiReader {
    struct SlotInfo { let name: String; let kind: BatteryDevice.Kind; let batteryFeature: UInt8; let unified: Bool }

    private var slots: [UInt8: SlotInfo] = [:]            // 칸별 기기 정보 (한 번 알아내면 재사용)
    private var last: [UInt8: (BatteryDevice, Date)] = [:]
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)   // 동글이 보내는 응답을 받을 자리 (앱이 끝날 때까지 유지)
    private var resp: [UInt8]?
    private var want: (idx: UInt8, feat: UInt8, fnsw: UInt8)?
    private let sw: UInt8 = 0x0A                          // 이 앱의 질문 표시 (로지텍 앱과 안 섞이게)

    /// 백그라운드 스레드에서 부를 것 (응답을 기다리느라 최대 몇 초 걸림)
    func read() -> [BatteryDevice] {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0x046D, kIOHIDPrimaryUsagePageKey: 0xFF00] as CFDictionary)
        guard IOHIDManagerOpen(mgr, 0) == kIOReturnSuccess else { return [] }
        defer { IOHIDManagerClose(mgr, 0) }
        let receivers = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> ?? []).filter {
            (IOHIDDeviceGetProperty($0, kIOHIDMaxOutputReportSizeKey as CFString) as? Int ?? 0) >= 20
        }
        guard let dev = receivers.first else { slots = [:]; last = [:]; return [] }   // 동글이 빠짐

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, { ctx, _, _, _, _, report, len in
            let me = Unmanaged<LogiReader>.fromOpaque(ctx!).takeUnretainedValue()
            let r = Array(UnsafeBufferPointer(start: report, count: len))
            guard r.count >= 4, let w = me.want, r[1] == w.idx else { return }
            if (r[2] == w.feat && r[3] == w.fnsw) || (r[2] == 0xFF && r[3] == w.feat) || r[2] == 0x8F { me.resp = r }
        }, ctx)
        guard let loop = CFRunLoopGetCurrent() else { return [] }
        IOHIDDeviceScheduleWithRunLoop(dev, loop, CFRunLoopMode.defaultMode.rawValue)
        defer {
            IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(dev, loop, CFRunLoopMode.defaultMode.rawValue)
        }

        var list: [BatteryDevice] = []
        for idx: UInt8 in 1...6 {
            if slots[idx] == nil { slots[idx] = identify(dev, idx) }
            guard let info = slots[idx] else { last[idx] = nil; continue }
            let r = info.unified ? call(dev, idx, info.batteryFeature, 1) : call(dev, idx, info.batteryFeature, 0)
            switch r {
            case .ok(let s):
                let pct = Int(s[0])
                let charging: Bool, plugged: Bool
                if info.unified {      // s[2]: 0 방전 1 충전 2 느린 충전 3 완충 4 오류 · s[3]: 외부 전원
                    charging = s[2] == 1 || s[2] == 2
                    plugged = s[2] == 3 || s[3] != 0
                } else {               // s[2]: 1 충전 2 거의 다 참 3 완충
                    charging = s[2] == 1 || s[2] == 2
                    plugged = s[2] == 3
                }
                let d = BatteryDevice(id: info.name, kind: info.kind, parts: [BatteryPart(label: "", percent: pct)],
                                      charging: charging, pluggedIn: plugged)
                last[idx] = (d, Date()); list.append(d)
            case .timeout:             // 절전 중일 수 있음 → 10분까지는 마지막 값 유지
                if let (d, t) = last[idx], Date().timeIntervalSince(t) < 600 { list.append(d) }
            case .error:               // 꺼졌거나 짝이 풀림 → 다음에 다시 알아냄
                slots[idx] = nil; last[idx] = nil
            }
        }
        return list
    }

    private enum Reply { case ok([UInt8]), error, timeout }

    private func call(_ dev: IOHIDDevice, _ idx: UInt8, _ feat: UInt8, _ fn: UInt8, _ params: [UInt8] = []) -> Reply {
        var msg = [UInt8](repeating: 0, count: 20)
        msg[0] = 0x11; msg[1] = idx; msg[2] = feat; msg[3] = (fn << 4) | sw
        for (i, p) in params.prefix(16).enumerated() { msg[4 + i] = p }
        want = (idx, feat, (fn << 4) | sw); resp = nil
        guard IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, msg, msg.count) == kIOReturnSuccess else { return .error }
        let end = Date().addingTimeInterval(2.0)
        while resp == nil && Date() < end { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
        want = nil
        guard let r = resp else { return .timeout }
        return r[2] == feat ? .ok(Array(r[4...])) : .error
    }

    private func featureIndex(_ dev: IOHIDDevice, _ idx: UInt8, _ id: UInt16) -> UInt8? {
        if case .ok(let r) = call(dev, idx, 0x00, 0x00, [UInt8(id >> 8), UInt8(id & 0xFF)]), r[0] != 0 { return r[0] }
        return nil
    }

    /// 칸에 기기가 있으면 이름·종류·배터리 기능 번호를 알아냄
    private func identify(_ dev: IOHIDDevice, _ idx: UInt8) -> SlotInfo? {
        guard let nameF = featureIndex(dev, idx, 0x0005) else { return nil }
        var name = ""
        if case .ok(let c) = call(dev, idx, nameF, 0) {
            let n = Int(c[0])
            while name.utf8.count < n, case .ok(let part) = call(dev, idx, nameF, 1, [UInt8(name.utf8.count)]) {
                let chunk = part.prefix(n - name.utf8.count).prefix { $0 != 0 }
                if chunk.isEmpty { break }
                name += String(decoding: chunk, as: UTF8.self)
            }
        }
        var kind: BatteryDevice.Kind = .other
        if case .ok(let t) = call(dev, idx, nameF, 2) {
            switch t[0] { case 0, 2: kind = .keyboard; case 3, 4, 5: kind = .mouse; default: kind = .other }
        }
        if let f = featureIndex(dev, idx, 0x1004) {
            return SlotInfo(name: name.isEmpty ? "Logitech" : name, kind: kind, batteryFeature: f, unified: true)
        }
        if let f = featureIndex(dev, idx, 0x1000) {
            return SlotInfo(name: name.isEmpty ? "Logitech" : name, kind: kind, batteryFeature: f, unified: false)
        }
        return nil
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

    /// 하단 재생 바의 해당 위치(0~1)를 누른 것처럼 만듦. <video>의 시간을 직접 바꾸면 곡 위치와 1초쯤 어긋나서 이 방식을 씀
    static func seekJS(_ fraction: Double) -> String {
        """
        (()=>{const b=document.querySelector('ytmusic-player-bar #progress-bar #sliderBar');if(!b)return 'none';\
        const r=b.getBoundingClientRect();if(!r.width)return 'none';\
        const o={bubbles:true,cancelable:true,composed:true,view:window,button:0,clientX:r.left+r.width*\(fraction),clientY:r.top+r.height/2};\
        b.dispatchEvent(new MouseEvent('mousedown',{...o,buttons:1}));\
        b.dispatchEvent(new MouseEvent('mouseup',o));b.dispatchEvent(new MouseEvent('click',o));return 'ok'})()
        """
    }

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

    // Chrome에 묻는 호출은 NISafe…(SafeBridge.m)로만 함. 직접 부르면 Chrome이 꺼지는 순간 앱까지 같이 꺼짐

    /// 화면이 있는 Chrome들에서 첫 번째 YouTube Music 탭을 찾아 body를 실행 (탭 번호는 1부터)
    static func withMusicTab(_ body: (SBApplication, AnyObject, AnyObject, Int, EventErrors) -> TabResult) -> TabResult {
        var denied = false
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: chromeID)
        where a.activationPolicy != .prohibited {                 // 화면 없는(headless) Chrome은 건너뜀
            guard let app = SBApplication(processIdentifier: a.processIdentifier) else { continue }
            let errs = EventErrors()
            app.delegate = errs
            app.timeout = 300                                      // 1/60초 단위 → 5초
            let wins = NISafeList(app, "windows").map { $0 as AnyObject }
            if errs.code == -1743 { denied = true; continue }      // 자동화 허용 거부
            for w in wins {
                let tabs = NISafeList(w, "tabs").map { $0 as AnyObject }
                for (i, t) in tabs.enumerated() {
                    let url = NISafeGet(t, "URL") as? String ?? ""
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
            let r = NISafeCall(tab, "executeJavascript:", js) as? String
            if let r, errs.code == 0 { return .ok(r) }
            return .noJS(NISafeGet(tab, "title") as? String ?? "")   // Chrome의 "Apple Events의 JavaScript 허용"이 꺼짐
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
                NISafeSet(win, "activeTabIndex", index)
                NISafeSet(win, "index", 1)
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

    enum Action: Equatable { case toggle, next, previous, seek(Double) }   // seek: 곡 전체에서의 위치 0~1
    static func send(_ a: Action, then: @escaping () -> Void) {
        guard chromeRunning else { return }
        let js: String
        switch a {
        case .toggle:   js = clickJS("#play-pause-button")
        case .next:     js = clickJS("ytmusic-player-bar .next-button")
        case .previous: js = clickJS("ytmusic-player-bar .previous-button")
        case .seek(let f): js = seekJS(min(max(f, 0), 1))
        }
        queue.async {
            let r = runJS(js)
            var detail = tag(r)
            if case .ok(let out) = r { detail = out }
            Log.write("music action \(a) -> \(detail)")
            DispatchQueue.main.async(execute: then)
        }
    }
}

// MARK: - 위젯 종류

enum WidgetKind: String, CaseIterable, Codable, Identifiable {
    case aiUsage, clock, apps, music, battery
    var id: String { rawValue }
    var title: String {
        switch self {
        case .aiUsage: return "AI 사용량"
        case .clock:   return "시계"
        case .apps:    return "앱 바로가기"
        case .music:   return "YouTube Music"
        case .battery: return "배터리"
        }
    }
    var icon: String {
        switch self {
        case .aiUsage: return "gauge.with.dots.needle.50percent"
        case .clock:   return "clock"
        case .apps:    return "square.grid.2x2"
        case .music:   return "music.note"
        case .battery: return "battery.75percent"
        }
    }
    var height: CGFloat {
        switch self {
        case .aiUsage: return 128
        case .clock:   return 56
        case .apps:    return 60
        case .music:   return 76
        case .battery: return 76      // 유튜브 뮤직 위젯과 같은 높이
        }
    }
}

// MARK: - 상태

enum IslandStage { case closed, minimal, full, alert }   // alert: 닫힌 상태에서 잠깐 튀어나오는 알림

// MARK: - 노치 알림 (AI 작업 · 기기 연결 · 충전기 · AI 한도)
// 노치가 닫혀 있을 때 아이폰 다이내믹 아일랜드처럼 작게 튀어나왔다가 들어간다. 소리는 없음.
//   허락 대기: 그 앱이 앞으로 오거나 에이전트가 다시 움직일 때까지 남음
//   작업 끝남 4.5초 · 연결·충전기·한도 2.5초

struct NotchAlert: Identifiable, Equatable {
    enum Kind: Equatable { case agentDone, agentWaiting, device, charger, limit }
    let id = UUID()
    let kind: Kind
    let title: String
    let subtitle: String
    var service: String? = nil          // 로고 (Claude · ChatGPT(Codex) · Gemini(Antigravity))
    var device: BatteryDevice? = nil    // 배터리 고리
    var tint: Color = .white            // 제목 색
    var appPath: String? = nil          // 누르면 앞으로 가져올 앱 (신호가 온 바로 그 앱)
    var session: String? = nil          // 같은 작업의 허락 대기를 지우려고
    var duration: TimeInterval? = nil   // nil이면 직접 처리할 때까지
    let created = Date()
}

/// 각 도구의 훅이 hooks/notch-hook.sh로 떨군 파일을 읽어 알림으로 바꿈
enum AgentEvents {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/NotchIsland/events"

    struct Event { let tool: String; let event: String; let appPath: String?; let nested: Bool; let json: [String: Any] }

    /// 쌓인 파일을 읽고 지움 (2분 넘은 건 버림)
    static func drain() -> [Event] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [Event] = []
        for n in names.sorted() where n.hasSuffix(".evt") {
            let path = dir + "/" + n
            defer { try? fm.removeItem(atPath: path) }
            if let t = Double(n.split(separator: "-").first ?? ""), Date().timeIntervalSince1970 - t > 120 { continue }
            guard let data = fm.contents(atPath: path), let nl = data.firstIndex(of: 0x0A) else { continue }
            let head = String(decoding: data[..<nl], as: UTF8.self).components(separatedBy: "\t")
            guard head.count >= 2 else { continue }
            let json = (try? JSONSerialization.jsonObject(with: data[(nl + 1)...])) as? [String: Any] ?? [:]
            let app = head.count >= 3 && !head[2].isEmpty ? head[2] : nil
            // nested: 다른 AI 도구가 부려서 돈 것 (예: Codex가 일하다가 claude 명령을 실행) → 사용자가 시킨 작업이 아님
            out.append(Event(tool: head[0], event: head[1], appPath: app, nested: head.count >= 4 && head[3] == "nested", json: json))
        }
        return out
    }
}

/// Codex 기록 파일(~/.codex/sessions/…/rollout-*.jsonl)에서 허락 요청이 어떻게 처리되고 있는지 읽음
enum CodexReview {
    /// reviewing: 자동 검토가 돌고 있음 · resolved: 요청 뒤에 명령 결과가 기록됨 (사람 없이 해결)
    static func state(transcript: String, session: String, offset: UInt64, since: Date) -> (reviewing: Bool, resolved: Bool) {
        var added = Data()
        if let h = FileHandle(forReadingAtPath: transcript) {
            try? h.seek(toOffset: offset)
            added = (try? h.read(upToCount: 2_000_000)) ?? Data()
            try? h.close()
        }
        if added.range(of: Data("call_output\"".utf8)) != nil { return (true, true) }
        if added.range(of: Data("\"guardian\"".utf8)) != nil { return (true, false) }
        // 자동 검토는 같은 폴더에 따로 기록 파일을 쓴다 (첫 줄에 guardian과 부모 작업 번호가 있음)
        let dir = (transcript as NSString).deletingLastPathComponent
        let fm = FileManager.default
        let parent = Data("\"parent_thread_id\":\"\(session)\"".utf8), mark = Data("\"guardian\"".utf8)
        for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where n.hasSuffix(".jsonl") {
            let path = dir + "/" + n
            guard path != transcript,
                  let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  m > since.addingTimeInterval(-3), let h = FileHandle(forReadingAtPath: path) else { continue }
            let head = (try? h.read(upToCount: 8192)) ?? Data()
            try? h.close()
            if head.range(of: parent) != nil, head.range(of: mark) != nil { return (true, false) }
        }
        return (false, false)
    }
}

/// Antigravity는 일을 나눠 맡긴 하위 작업(브라우저 보기·이미지 만들기 등)이 끝날 때도 본 작업과 똑같은 Stop 신호를 보낸다.
/// 신호 안에는 구분할 표시가 없어서 대화 기록의 첫 줄을 본다: 사용자가 보낸 말로 시작하면 본 작업, 아니면 하위 작업
/// (2026-12-19 과거 대화 91개를 Antigravity 저장소의 부모 대화 값과 비교해 모두 일치)
enum AntigravityTask {
    static func isSubtask(conversation: String?, transcript: String?) -> Bool {
        var paths = transcript.map { [$0] } ?? []
        if let c = conversation, UUID(uuidString: c) != nil {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            paths += ["antigravity", "antigravity-cli"].map { "\(home)/.gemini/\($0)/brain/\(c)/.system_generated/logs/transcript.jsonl" }
        }
        for p in paths {
            guard let h = FileHandle(forReadingAtPath: p) else { continue }
            let head = (try? h.read(upToCount: 1_000_000)) ?? Data()
            try? h.close()
            guard let nl = head.firstIndex(of: 0x0A),
                  let first = (try? JSONSerialization.jsonObject(with: head[..<nl])) as? [String: Any],
                  let type = first["type"] as? String else { continue }
            return type != "USER_INPUT"
        }
        return false        // 기록을 못 읽으면 본 작업으로 보고 알림
    }
}

/// 블루투스 기기 연결 · 전원(충전기) 변화를 시스템에서 바로 받음 (주기적으로 묻지 않음)
final class ConnectionWatcher: NSObject {
    var onBluetoothConnect: ((_ name: String, _ isAudio: Bool) -> Void)?
    var onPowerChange: (() -> Void)?
    private var started = Date()
    private var btNote: IOBluetoothUserNotification?

    func start() {
        started = Date()
        btNote = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(connected(_:device:)))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<ConnectionWatcher>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { me.onPowerChange?() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }

    @objc func connected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        // 등록하자마자 이미 연결된 기기들도 한 번씩 알려줘서, 처음 10초는 무시
        guard Date().timeIntervalSince(started) > 10 else { return }
        // 이 알림은 메인 스레드가 아닌 곳에서 와서, 메인으로 넘긴 뒤 처리 (그냥 부르면 앱이 강제 종료됨: 실제로 3번 겪음)
        let name = device.name ?? ""
        let isAudio = device.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio)
        DispatchQueue.main.async { [weak self] in self?.onBluetoothConnect?(name, isAudio) }
    }
}

@MainActor
final class IslandModel: ObservableObject {
    @Published var stage: IslandStage = .closed
    @Published var editing = false
    @Published var now = Date()
    @Published var nowPlaying: NowPlaying?
    @Published var musicStatus: MusicStatus = .idle
    @Published var batteries: [BatteryDevice] = []

    // 알림
    @Published var alerts: [NotchAlert] = []
    /// 노치에 그리고 있는 알림. 목록에서 지워져도 노치가 다 닫힐 때까지 들고 있음
    /// (바로 비우면 글자가 툭 꺼진 뒤 빈 노치만 줄어들어서 한 번 끊겨 보였음: 느린 재생으로 확인)
    @Published var shownAlert: NotchAlert?
    private var alertShownAt: [UUID: Date] = [:]
    /// 지금 보여줄 알림: 잠깐 뜨는 것(작업 끝남·연결·한도)을 먼저 순서대로, 없으면 가장 최근의 허락 대기
    var currentAlert: NotchAlert? { alerts.first { $0.duration != nil } ?? alerts.last }
    var waitingCount: Int { alerts.filter { $0.kind == .agentWaiting }.count }

    func post(_ a: NotchAlert) {
        if let s = a.session { alerts.removeAll { $0.kind == .agentWaiting && $0.session == s } }   // 같은 작업의 이전 허락 대기는 교체
        alerts.append(a)
        if alerts.count > 8 { alerts.removeFirst(alerts.count - 8) }
        Log.write("alert \(a.kind) \(a.title) · \(a.subtitle) app=\(a.appPath ?? "-")")
    }
    /// 매 화면 갱신마다: 보인 지 시간이 다 된 알림, 너무 오래 기다린 알림(노치를 쓰는 동안 쌓인 것) 정리
    func tickAlerts(showing: Bool) {
        let now = Date()
        if let a = currentAlert, a != shownAlert {
            if shownAlert == nil || !showing { shownAlert = a }                       // 새로 뜰 때는 노치가 열리는 움직임에 맡김
            else { withAnimation(.easeInOut(duration: 0.25)) { shownAlert = a } }    // 떠 있는 알림이 다른 알림으로 바뀔 때는 겹쳐서 바꿈
        }
        if showing, let a = currentAlert, alertShownAt[a.id] == nil { alertShownAt[a.id] = now }
        let before = alerts.count
        alerts.removeAll { a in
            guard let d = a.duration else { return false }
            if let t = alertShownAt[a.id] { return now.timeIntervalSince(t) > d }
            return now.timeIntervalSince(a.created) > 30
        }
        if alerts.count != before { alertShownAt = alertShownAt.filter { id, _ in alerts.contains { $0.id == id } } }
    }
    /// 그 앱이 앞으로 오면(노치 클릭 · 스와이프 · Cmd+Tab 무엇이든) 그 앱의 AI 알림을 지움
    func clearAgentAlerts(appPath: String) {
        alerts.removeAll { ($0.kind == .agentWaiting || $0.kind == .agentDone) && $0.appPath == appPath }
    }
    func tapAlert() {
        guard let a = currentAlert else { return }
        alerts.removeAll { $0.id == a.id }
        stage = .closed
        switch a.kind {
        case .agentDone, .agentWaiting:
            guard let p = a.appPath else { return }
            alerts.removeAll { $0.appPath == p && ($0.kind == .agentWaiting || $0.kind == .agentDone) }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: p), configuration: cfg)
        case .device, .charger:
            if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings"), a.kind == .device { NSWorkspace.shared.open(url) }
        case .limit:
            if let s = a.service { openService(s) }
        }
    }

    // AI 작업 신호 → 알림
    func ingestAgentEvents() {
        for e in AgentEvents.drain() { handleAgentEvent(e) }
    }
    private func handleAgentEvent(_ e: AgentEvents.Event) {
        let j = e.json
        let (service, tool): (String, String) = switch e.tool {
            case "codex": ("ChatGPT", "Codex")
            case "antigravity": ("Gemini", "Antigravity")
            default: ("Claude", "Claude Code")
        }
        let session = (j["session_id"] ?? j["conversationId"]) as? String
        let folder = (j["cwd"] as? String) ?? (j["workspacePaths"] as? [String])?.first ?? ""
        let project = folder.isEmpty ? "" : URL(fileURLWithPath: folder).lastPathComponent
        Log.write("agent event \(e.tool) \(e.event) app=\(e.appPath ?? "-") project=\(project)\(e.nested ? " nested(skip)" : "")")
        if e.nested { return }

        var kind: NotchAlert.Kind
        var asked = ""          // 허락을 구하는 도구 이름 (예: Bash)
        switch (e.tool, e.event) {
        case (_, "UserPromptSubmit"):                       // 다시 움직이기 시작함 → 그 작업의 허락 대기 지움
            if let session { alerts.removeAll { $0.kind == .agentWaiting && $0.session == session }; heldWaiting[session] = nil }
            return
        case ("antigravity", "Stop"):
            // 완전히 멈췄을 때만 (하위 작업이 이어지거나, 사용자가 직접 멈춘 건 빼고)
            if (j["fullyIdle"] as? Bool) == false || (j["continuationActive"] as? Bool) == true
                || (j["terminationReason"] as? String) == "USER_CANCELED" { return }
            // 하위 작업이 끝난 것. 본 작업이 결과를 받아 이어가고, 다 끝나면 자기 신호를 따로 보낸다
            if AntigravityTask.isSubtask(conversation: session, transcript: j["transcriptPath"] as? String) {
                Log.write("antigravity subtask done (no alert) \(session ?? "-")")
                return
            }
            kind = .agentDone
        case (_, "Stop"):
            if (j["stop_hook_active"] as? Bool) == true { return }
            kind = .agentDone
        case ("claude", "Notification"):
            let type = j["notification_type"] as? String
            let msg = (j["message"] as? String ?? "").lowercased()
            guard type == "permission_prompt" || (type == nil && msg.contains("permission")) else { return }
            kind = .agentWaiting
        case ("codex", "PermissionRequest"), ("claude", "PermissionRequest"):   // Claude는 Notification과 둘 다 올 수 있음 → 같은 작업이면 하나로 합쳐짐
            kind = .agentWaiting
            if let t = j["tool_name"] as? String { asked = t }
        default:
            return
        }
        // 이미 그 앱을 보고 있으면 띄우지 않음
        if let p = e.appPath, NSWorkspace.shared.frontmostApplication?.bundleURL?.path == p { return }
        if kind == .agentDone, let session { alerts.removeAll { $0.kind == .agentWaiting && $0.session == session }; heldWaiting[session] = nil }
        // 여러 작업을 동시에 돌릴 때 어느 작업인지 먼저 보이게: 윗줄은 작업 폴더 이름, 아랫줄은 도구 이름
        let who = project.isEmpty ? tool : project
        let alert = NotchAlert(kind: kind,
                        title: kind == .agentDone ? "\(who) 작업 끝남" : "\(who) 허락 기다리는 중",
                        subtitle: (project.isEmpty ? "" : tool) + (asked.isEmpty ? "" : (project.isEmpty ? asked : ", \(asked)")),
                        service: service,
                        tint: kind == .agentWaiting ? Color(red: 1.0, green: 0.78, blue: 0.3) : .white,
                        appPath: e.appPath, session: session,
                        duration: kind == .agentDone ? 4.5 : nil)
        if e.tool == "codex", kind == .agentWaiting, let session, let tp = j["transcript_path"] as? String {
            holdCodexWaiting(alert, transcript: tp, session: session)
        } else {
            post(alert)
        }
    }

    // Codex의 허락 요청은 사람에게 묻기 전에 Codex의 자동 검토(guardian)가 먼저 받아서 2~10초 안에 대신 판단하는 일이 많다.
    // 그때도 같은 신호가 오고 신호 안에는 구분할 표시가 없어서(2026-12-18 실제 신호로 확인), Codex 기록 파일을 보고 가린다:
    //   자동 검토가 돌고 있으면 기다렸다가, 명령 결과가 기록되면(=사람 없이 해결됨) 알리지 않고, 30초쯤 지나도 그대로면 알린다.
    private var heldWaiting: [String: UUID] = [:]
    private func holdCodexWaiting(_ alert: NotchAlert, transcript: String, session: String) {
        let token = UUID()
        heldWaiting[session] = token
        let offset = ((try? FileManager.default.attributesOfItem(atPath: transcript))?[.size] as? NSNumber)?.uint64Value ?? 0
        checkHeldWaiting(alert, transcript: transcript, session: session, offset: offset, since: Date(), token: token, round: 0)
    }
    private func checkHeldWaiting(_ alert: NotchAlert, transcript: String, session: String, offset: UInt64, since: Date, token: UUID, round: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (round == 0 ? 1.5 : 2.0)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.heldWaiting[session] == token else { return }      // 그 사이 작업이 다시 움직였거나 끝남
                let st = CodexReview.state(transcript: transcript, session: session, offset: offset, since: since)
                if st.resolved {
                    self.heldWaiting[session] = nil
                    Log.write("codex permission auto-reviewed (no alert)")
                    return
                }
                if st.reviewing, round < 15 {
                    self.checkHeldWaiting(alert, transcript: transcript, session: session, offset: offset, since: since, token: token, round: round + 1)
                    return
                }
                self.heldWaiting[session] = nil
                if let p = alert.appPath, NSWorkspace.shared.frontmostApplication?.bundleURL?.path == p { return }
                self.post(alert)
            }
        }
    }

    // 기기 연결 · 충전기
    private var recentConnectAt: [String: Date] = [:]     // 방금 진짜로 연결된 오디오 기기
    private var selfConnectAt: [String: Date] = [:]       // 이 앱이 배터리를 읽으려고 접속한 시각
    private var connectAlerted: [String: Date] = [:]
    private var macPowered: Bool?
    func bluetoothConnected(_ name: String, isAudio: Bool) {
        // 배터리를 읽으려고 이 앱이 접속해도 시스템은 "연결됨"이라고 알려준다. 거기에 또 반응하면
        // 읽기 → 연결 알림 → 다시 읽기가 끝없이 반복되므로, 오디오 기기가 스스로 연결된 것만 받는다
        guard isAudio else { return }
        if let t = selfConnectAt[name], Date().timeIntervalSince(t) < 20 { return }
        recentConnectAt[name] = Date()
        Log.write("bluetooth connected \(name)")
        // 배터리 값은 연결되고 몇 초 뒤에 나와서, 조금 기다렸다 몇 번 읽음
        for delay in [2.5, 6.0, 12.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshBattery(force: true) }
        }
    }
    func powerChanged() {
        guard let mac = BatteryReader.readMac() else { return }
        let now = mac.powered
        if let was = macPowered, !was, now {
            post(NotchAlert(kind: .charger, title: mac.charging ? "충전 중" : "전원 연결됨",
                            subtitle: "\(mac.name) \(mac.ringPercent)%", device: mac, duration: 2.5))
        }
        macPowered = now
        refreshBattery()
    }
    /// 배터리 목록이 바뀔 때: 방금 블루투스로 연결된 에어팟·헤드폰이 새로 나타났으면 알림
    private func checkNewAudio(old: [BatteryDevice], new: [BatteryDevice]) {
        let oldNames = Set(old.map(\.name))
        for d in new where d.group == .audio && !oldNames.contains(d.name) {
            guard let c = recentConnectAt[d.name], Date().timeIntervalSince(c) < 30 else { continue }
            if let t = connectAlerted[d.name], Date().timeIntervalSince(t) < 60 { continue }
            connectAlerted[d.name] = Date()
            post(NotchAlert(kind: .device, title: d.name, subtitle: "연결됨 \(d.ringPercent)%", device: d, duration: 2.5))
        }
    }

    // AI 한도: 창(5시간·주간 등)마다 0 / 80 / 100 단계를 기억해 두고, 단계가 바뀔 때만 알림
    private var limitLevel: [String: Int] = [:]
    /// seed: 앱을 켤 때 저장돼 있던 값으로 단계만 기억 (알림 없음). 이게 없으면 켠 뒤 처음 받은 값이
    /// "처음 본 값"이 돼서, 앱이 꺼져 있던 사이에 80%를 넘은 걸 알리지 못한다
    func checkLimits(seed: Bool = false) {
        let now = Date()
        for (s, u) in usages {
            let wins: [(String, UsageWindow?)] = [("5시간", u.fiveHour), ("주간", u.weekly), ("일일", u.daily),
                                                   ("\(u.modelWeeklyName ?? "모델") 주간", u.modelWeekly)]
            for (label, w) in wins {
                guard let w else { continue }
                let pct = effectivePercent(w, now: now)
                let key = s + "|" + label
                var level = pct >= 100 ? 100 : (pct >= 80 ? 80 : 0)
                // 80% 언저리에서 오르내릴 때 같은 경고가 되풀이되지 않게, 50% 아래로 내려가야 80% 단계를 푼다
                if limitLevel[key] == 80, level == 0, pct >= 50 { level = 80 }
                defer { limitLevel[key] = level }
                guard !seed, let was = limitLevel[key], was != level else { continue }   // 처음 본 값은 알리지 않음
                let name = name(of: s)
                let reset = resetText(w.resetsAt, now: now)
                if level > was {
                    post(NotchAlert(kind: .limit,
                                    title: level == 100 ? "\(name) \(label) 한도 다 씀" : "\(name) \(label) 한도 80%",
                                    subtitle: reset.isEmpty ? "" : "초기화 \(reset)", service: s,
                                    tint: level == 100 ? BatteryRing.red : Color(red: 1.0, green: 0.62, blue: 0.2),
                                    duration: 2.5))
                } else if was == 100 {
                    post(NotchAlert(kind: .limit, title: "\(name) 다시 쓸 수 있어요", subtitle: "\(label) 한도 초기화",
                                    service: s, tint: BatteryRing.green, duration: 2.5))
                } else {
                    // 80%를 넘었다가 100%까지는 안 가고 초기화된 경우
                    post(NotchAlert(kind: .limit, title: "\(name) \(label) 한도 초기화", subtitle: "80% 넘었던 한도가 풀렸어요",
                                    service: s, tint: BatteryRing.green, duration: 2.5))
                }
            }
        }
    }
    /// 배터리 위젯 순서 (기기 종류 단위)
    @Published var batteryOrder: [BatteryGroup] = {
        let saved = (UserDefaults.standard.stringArray(forKey: "batteryOrder") ?? []).compactMap(BatteryGroup.init(rawValue:))
        return saved + BatteryGroup.defaultOrder.filter { !saved.contains($0) }      // 새로 생긴 종류는 뒤에 붙임
    }() {
        didSet {
            UserDefaults.standard.set(batteryOrder.map(\.rawValue), forKey: "batteryOrder")
            publishBatteries()
        }
    }
    func moveBattery(_ g: BatteryGroup, by delta: Int) {
        guard let i = batteryOrder.firstIndex(of: g) else { return }
        let j = i + delta
        guard batteryOrder.indices.contains(j) else { return }
        batteryOrder.swapAt(i, j)
    }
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
    // API 키 · 직접 추가 서비스 — 비밀값이라 맥 키체인에 저장 (SecretStore)
    @Published var apiKeys: [String: String] = [:] { didSet { saveSecrets() } }
    @Published var customs: [CustomService] = [] { didSet { saveSecrets() } }
    enum SecretsState { case loading, ready, blocked }
    @Published var secretsState = SecretsState.loading      // ready가 아니면 저장하지 않음 (못 읽은 키를 빈 값으로 덮어쓰지 않게)
    @Published var secretsSaveFailed = false
    @Published var legacySecretsLeft = false

    @Published var notchSize: CGSize      // 화면이 바뀌면(원격 접속 등) 다시 재서 넣음
    private let d = UserDefaults.standard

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
        checkLimits(seed: true)
        loadSecrets()
    }

    private func save() {
        d.set(widgets.map(\.rawValue), forKey: "widgets")
        d.set(apps, forKey: "apps")
        d.set(enabledServices, forKey: "enabledServices")
        d.set(claudeConnected, forKey: "claudeConnected")
        if let data = try? JSONEncoder().encode(usages) { d.set(data, forKey: "usages") }
    }

    /// 허용 창이 떠 있는 동안 앱이 멈추지 않게 뒤에서 읽음
    func loadSecrets() {
        if debugStage != nil { return }            // 디버그 실행은 키체인을 건드리지 않음
        secretsState = .loading
        SecretStore.queue.async {
            let r = SecretStore.load(), left = SecretStore.legacyLeft
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.legacySecretsLeft = left
                guard case .ok(let s) = r else { self.secretsState = .blocked; return }
                self.apiKeys = s.apiKeys
                self.customs = s.customs
                self.secretsState = .ready
                for id in self.visibleServices where s.apiKeys[id] != nil || s.customs.contains(where: { $0.serviceID == id }) {
                    self.refresh(id, minInterval: 0)
                }
            }
        }
    }

    private func saveSecrets() {
        guard secretsState == .ready else { return }
        let s = SecretStore.Secrets(apiKeys: apiKeys.filter { !$0.value.isEmpty }, customs: customs)
        SecretStore.queue.async {
            let ok = SecretStore.write(s)
            DispatchQueue.main.async { [weak self] in self?.secretsSaveFailed = !ok }
        }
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

    // Claude 카드의 "로그인" 버튼
    @Published var claudeLoggingIn = false
    func loginClaude() {
        guard !claudeLoggingIn else { return }
        claudeLoggingIn = true
        Task {
            _ = await Task.detached { ClaudeProvider.login() }.value
            claudeLoggingIn = false
            refresh("Claude", minInterval: 0)
        }
    }
    func cancelClaudeLogin() { ClaudeProvider.cancelLogin() }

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
        case .minimal, .alert: return CGSize(width: notchSize.width + 240, height: notchSize.height + 44)
        case .full:
            let top = notchSize.height + 14, toolbar: CGFloat = 34, bottom: CGFloat = 14, gap: CGFloat = 10
            let body: CGFloat
            if editing {
                body = CGFloat(WidgetKind.allCases.count + 3) * 40 + 3   // +3줄: 배터리 순서, 리퀴드 글래스, AI 서비스 관리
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
        if k == .battery { refreshBattery() }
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
        if service == "Obsidian" { refreshGraph(now); return }     // 사용량이 아니라 노트 그래프
        // Claude는 사용자가 "연결하기"를 누르기 전엔 키체인을 건드리지 않음 (허용 창 방지)
        if service == "Claude" && !claudeConnected {
            var u = AIUsage(service: "Claude"); u.needsConnect = true
            merge(u); return
        }
        if service == "Claude", let d = debugStage, d.hasPrefix("login") {     // 디버그: 로그인 버튼 화면 확인용
            var u = AIUsage(service: "Claude"); u.error = "로그아웃됨"; u.needsLogin = true
            usages["Claude"] = u; claudeLoggingIn = d.contains("wait"); return
        }
        // 키체인을 아직 못 읽었으면 키 없이 묻지 않음 (다 읽으면 loadSecrets가 다시 부름)
        if serviceCatalog.first(where: { $0.id == service })?.kind == .apiKey, secretsState != .ready {
            if secretsState == .blocked {
                var u = AIUsage(service: service); u.error = "키체인 거부됨 · 설정에서 다시 시도"
                merge(u)
            }
            return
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

    // Obsidian 그래프 — 노치가 닫혀 있을 때는 처음 한 번만 읽고, 그 뒤로는 펼칠 때 바뀐 게 있으면 다시 그림
    @Published var noteGraph: NoteGraph?
    @Published var noteGraphError: String?
    @Published var noteGalaxy: NoteGalaxy?       // 은하 플러그인이 켜져 있을 때만
    private var noteGraphSignature: Int?
    private var graphInFlight = false      // 사용량의 "불러오는 중…" 표시와 섞이지 않게 따로 셈
    private func refreshGraph(_ now: Date) {
        guard !graphInFlight, noteGraph == nil || stage != .closed else { return }
        graphInFlight = true; lastAttempt["Obsidian"] = now
        let known = noteGraph == nil ? nil : noteGraphSignature
        Task {
            let r = await Task.detached(priority: .utility) { ObsidianGraph.fetch(known: known) }.value
            graphInFlight = false
            if let g = r.graph, g != noteGraph {
                noteGraph = g
                Log.write("obsidian graph nodes=\(g.nodes.count) links=\(g.edges.count)")
            }
            if let s = r.signature {
                if s != known, r.galaxy != noteGalaxy { noteGalaxy = r.galaxy }
                noteGraphSignature = s
            }
            if r.error != noteGraphError { noteGraphError = r.error }
        }
    }

    // 배터리 — 배터리 위젯이 켜져 있을 때만 읽음 (읽기는 백그라운드에서)
    private var batteryInFlight = false
    // 로지텍 동글 기기: 답을 기다리느라 느릴 수 있어서 전용 줄에서 물어봄 (열려 있으면 1분, 닫혀 있으면 5분마다)
    private let logi = LogiReader()
    private let logiQueue = DispatchQueue(label: "notchisland.logi")
    private var logiDevices: [BatteryDevice] = []
    private var logiInFlight = false
    private var logiLast = Date.distantPast
    private var systemDevices: [BatteryDevice] = []
    // 근처 기기(아이폰·아이패드·BLE 헤드폰): 1분마다
    private lazy var nearby: NearbyBatteryReader = {
        let r = NearbyBatteryReader()
        r.onUpdate = { list in DispatchQueue.main.async { [weak self] in self?.nearbyDevices = list; self?.publishBatteries() } }
        r.onWillConnect = { name in DispatchQueue.main.async { [weak self] in self?.selfConnectAt[name] = Date() } }
        return r
    }()
    private var nearbyDevices: [BatteryDevice] = []
    private var nearbyLast = Date.distantPast

    func refreshBattery(force: Bool = false) {
        guard widgets.contains(.battery) else { return }
        if force { nearbyLast = .distantPast }
        if !batteryInFlight {
            batteryInFlight = true
            Task {
                let r = await Task.detached { BatteryReader.read() }.value
                systemDevices = r.devices
                wiredKinds = r.wired
                publishBatteries()
                batteryInFlight = false
                // 근처 기기(블루투스 접속)는 열려 있으면 1분, 닫혀 있으면 5분마다
                if Date().timeIntervalSince(nearbyLast) >= (stage == .closed ? 300 : 60) {
                    nearbyLast = Date()
                    nearby.refresh(paired: r.paired)
                }
            }
        }
        if !logiInFlight && Date().timeIntervalSince(logiLast) >= (stage == .closed ? 300 : 60) {
            logiInFlight = true
            logiLast = Date()
            let reader = logi
            logiQueue.async {
                let list = reader.read()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if list.count != self.logiDevices.count { Log.write("battery: logitech devices \(list.count)") }
                    self.logiDevices = list
                    self.publishBatteries()
                    self.logiInFlight = false
                }
            }
        }
    }
    private var wiredKinds = Set<BatteryDevice.Kind>()     // 이 맥에 케이블로 꽂힌 아이폰·아이패드
    private func publishBatteries() {
        // 같은 기기를 두 곳에서 읽으면 system_profiler 쪽(에어팟 왼쪽·오른쪽 등 더 자세함)을 씀
        let names = Set(systemDevices.map(\.name))
        var all = systemDevices + nearbyDevices.filter { !names.contains($0.name) } + logiDevices
        // 케이블로 꽂힌 아이폰·아이패드는 전원 표시. USB로는 이름을 알 수 없어서, 그 종류가 목록에 하나뿐일 때만 (둘이면 어느 쪽인지 모름)
        for k in wiredKinds where all.filter({ $0.kind == k }).count == 1 {
            if let i = all.firstIndex(where: { $0.kind == k }) { all[i].pluggedIn = true }
        }
        func rank(_ g: BatteryGroup) -> Int { batteryOrder.firstIndex(of: g) ?? batteryOrder.count }
        let sorted = all.sorted { (rank($0.group), $0.name) < (rank($1.group), $1.name) }
        if sorted != batteries {
            checkNewAudio(old: batteries, new: sorted)
            batteries = sorted
        }
    }

    // YouTube Music — 음악 위젯이 켜져 있을 때만 읽음
    func refreshMusic() {
        guard widgets.contains(.music) else { return }
        MusicBridge.read { [weak self] status, np in
            guard let self else { return }
            if self.musicStatus != status { self.musicStatus = status }
            if let np {
                // 방금 위치를 옮겼으면, 옮기기 전에 읽은 값이 늦게 와서 바가 되돌아가지 않게 잠깐 무시
                if Date() < self.seekHold, self.nowPlaying?.title == np.title { return }
                // 진행 위치만 조금 바뀐 거면 화면 추정값을 그대로 둠 (1초마다 다시 그리지 않게)
                if let old = self.nowPlaying, old.title == np.title, old.playing == np.playing,
                   abs(old.progress(at: np.readAt) * old.duration - np.position) < 2 { return }
                self.nowPlaying = np
            } else if status == .idle {
                self.nowPlaying = nil
            }
        }
    }
    var seekHold = Date.distantPast
    var seeking = false          // 재생 바를 잡고 있는 중 (섬이 닫히지 않게)
    func seekMusic(to fraction: Double) {
        guard var n = nowPlaying, n.duration > 0 else { return }
        n.position = fraction * n.duration; n.readAt = Date(); nowPlaying = n    // 놓자마자 화면부터 바꿈
        seekHold = Date().addingTimeInterval(1.2)
        MusicBridge.send(.seek(fraction)) { }      // 실제 위치는 1초마다 읽는 refreshMusic이 맞춤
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
        "Obsidian":    (["md.obsidian"], "https://obsidian.md"),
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
            old.needsLogin = new.needsLogin
            old.plan = new.plan ?? old.plan
            result = old
        }
        if usages[new.service] != result { usages[new.service] = result; checkLimits() }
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
            if let i = antigravity() { r = (i, false) }      // 이 카드의 표시 이름은 Antigravity
        default:
            // 같은 이름의 앱이 설치돼 있으면 그 앱 아이콘 (예: /Applications/DeepSeek.app)
            let path = "/Applications/\(s).app"
            if FileManager.default.fileExists(atPath: path) { r = (NSWorkspace.shared.icon(forFile: path), false) }
        }
        cache[s] = r
        return r
    }
    /// Antigravity IDE 안의 배경 없는 로고, 없으면 설치된 Antigravity 앱 아이콘.
    /// 로고 SVG는 macOS가 잘못 그려서(일부만 보임) 그 안에 든 PNG를 꺼내 씀
    private static func antigravity() -> NSImage? {
        let ide = "/Applications/Antigravity IDE.app", mark = "data:image/png;base64,"
        if let svg = try? String(contentsOfFile: ide + "/Contents/Resources/app/out/vs/platform/browserOnboarding/static/antigravity.svg", encoding: .utf8),
           let a = svg.range(of: mark), let b = svg[a.upperBound...].firstIndex(of: "\""),
           let d = Data(base64Encoded: String(svg[a.upperBound..<b])), let i = NSImage(data: d) { return i }
        return ["/Applications/Antigravity.app", ide].first { FileManager.default.fileExists(atPath: $0) }
            .map { NSWorkspace.shared.icon(forFile: $0) }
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
    case "Obsidian":    return Color(red: 0.655, green: 0.545, blue: 0.98)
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
        let small = model.stage == .minimal || model.stage == .alert
        let radius: CGFloat = model.stage == .closed ? 10 : (small ? 22 : 30)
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

                // 안쪽 유리 칸들은 각자 그린다. GlassEffectContainer로 묶으면 미니멀→풀로 바뀌는 동안
                // 내용이 왼쪽으로 쏠렸다 돌아와서(느린 재생으로 확인) 묶지 않음
                content
                    .environment(\.islandGlass, model.glassOn)
                    // 미니멀은 예전 간격(+6), 풀은 노치와 여유 있게(+12)
                    // 알림은 크기는 미니멀과 같지만 글자가 두 줄이라, 노치에서 조금 더 띄우고 아래 여백을 줄임
                    .padding(.top, model.notchSize.height + (model.stage == .alert ? 11 : (small ? 6 : 12)))
                    .padding(.horizontal, 16)
                    .padding(.bottom, model.stage == .alert ? 5 : 14)
                    .opacity(closed ? 0 : 1)
                    // 글자 투명도는 스프링 대신 짧고 곧게: 스프링을 따라가면 닫히는 동안 글자가 유리 아래 흐릿하게 남아 보였음
                    .animation(.easeOut(duration: closed ? 0.12 : 0.25), value: closed)
            }
            .frame(width: s.width, height: s.height)
            .clipShape(shape)
            .contentShape(shape)
            .onTapGesture {
                if model.stage == .minimal { model.stage = .full; model.refreshUsage() }
                else if model.stage == .alert { model.tapAlert() }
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
        case .alert:   AlertView(model: model).transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
        case .full:    full.transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
        }
    }

    var full: some View {
        VStack(spacing: 10) {
            if model.editing {
                EditView(model: model)
            } else if model.widgets.isEmpty {
                Text("⚙ 위젯 편집에서 보고 싶은 위젯을 켜 주세요")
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
        case .battery: BatteryWidget(model: model)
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

/// 노치에서 잠깐 튀어나오는 알림 한 줄
struct AlertView: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        if let a = model.shownAlert {
            HStack(spacing: 10) {
                Group {
                    if let d = a.device { BatteryRing(device: d, size: 26) }
                    else if let s = a.service { ServiceLogo(service: s, size: 20) }
                }
                .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(a.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(a.tint).lineLimit(1)
                    if !a.subtitle.isEmpty {
                        Text(a.subtitle).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if a.kind == .agentWaiting && model.waitingCount > 1 {      // 허락 대기가 더 있으면 개수
                    Text("+\(model.waitingCount - 1)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .id(a.id)
            .transition(.opacity)
            .contentShape(Rectangle())
        }
    }
}

struct MinimalView: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        HStack(spacing: 12) {
            switch model.widgets.first {
            case .aiUsage:
                ForEach(model.visibleServices.filter { $0 != "Obsidian" }.prefix(3), id: \.self) { s in   // 그래프는 % 숫자가 없음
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
            case .battery:
                ForEach(model.batteries.prefix(3)) { b in
                    HStack(spacing: 4) {
                        Image(systemName: b.symbol).font(.system(size: 12))
                        Text("\(b.lowest)%").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(b.powered ? BatteryRing.green : (b.isLow ? BatteryRing.red : .white))
                    }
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
                Text("설정에서 볼 AI 서비스를 골라 주세요").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.buttonStyle(.plain)
        } else {
            VStack(spacing: IslandModel.cardGap) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.self) { s in
                            if s == "Obsidian" {
                                GraphCard(graph: model.noteGraph, galaxy: model.noteGalaxy, error: model.noteGraphError, clickable: !model.editing)
                                    .contentShape(Rectangle())
                                    .onTapGesture { if !model.editing { model.openService(s) } }
                                    .help("눌러서 Obsidian 열기")
                                    .debugFrame("card \(s)")
                            } else {
                                UsageCard(service: s, name: model.name(of: s), usage: model.usages[s], now: model.now,
                                          onConnect: { model.connectClaude() },
                                          loggingIn: s == "Claude" && model.claudeLoggingIn,
                                          onLogin: { model.loginClaude() }, onCancelLogin: { model.cancelClaudeLogin() },
                                          clickable: IslandModel.serviceLaunch[s] != nil && !model.editing
                                                     && model.usages[s]?.needsConnect != true
                                                     && model.usages[s]?.needsLogin != true)
                                    .contentShape(Rectangle())
                                    .onTapGesture {      // "연결하기"·"로그인" 버튼은 버튼이 먼저 받음
                                        guard !model.editing, model.usages[s]?.needsConnect != true,
                                              model.usages[s]?.needsLogin != true else { return }
                                        model.openService(s)
                                    }
                                    .help(IslandModel.serviceLaunch[s] == nil ? "" : "눌러서 \(model.name(of: s)) 열기")
                                    .debugFrame("card \(s)")
                            }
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
// MARK: 리퀴드 글래스 바탕
// 편집 화면의 "Liquid Glass" 스위치가 켜져 있으면 위젯 칸·칩·버튼 바탕을 애플 리퀴드 글래스(뒤를 실제로 휘어 보여주는 유리)로,
// 꺼져 있으면 예전처럼 반투명 흰 판으로 그린다

struct IslandGlassKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var islandGlass: Bool {
        get { self[IslandGlassKey.self] }
        set { self[IslandGlassKey.self] = newValue }
    }
}

struct CardBackground<S: Shape>: ViewModifier {
    @Environment(\.islandGlass) private var glass
    let shape: S
    var fill: Color = .white.opacity(0.08)   // 유리를 껐을 때 판 색
    var tint: Color? = nil                    // 유리에 섞을 색 (예: 충전 중 초록)
    var interactive = false                   // 누르면 유리가 반응
    func body(content: Content) -> some View {
        if glass {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            content.background(fill, in: shape)
        }
    }
}

extension View {
    func card(_ radius: CGFloat = 14, fill: Color = .white.opacity(0.08), tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(CardBackground(shape: RoundedRectangle(cornerRadius: radius), fill: fill, tint: tint, interactive: interactive))
    }
}

struct HoverCard: ViewModifier {
    var color: Color
    var enabled = true
    @State private var hovered = false
    func body(content: Content) -> some View {
        let lit = enabled && hovered
        content
            .card(fill: .white.opacity(lit ? 0.16 : 0.08), tint: lit ? color.opacity(0.18) : nil)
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
    var loggingIn = false          // "로그인"을 눌러 브라우저 승인을 기다리는 중
    var onLogin: () -> Void = {}
    var onCancelLogin: () -> Void = {}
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
                Text("허용 창이 뜨면 \"항상 허용\"을 눌러 주세요")
                    .font(.system(size: 8)).foregroundStyle(.white.opacity(0.45)).lineLimit(2)
                Spacer(minLength: 0)
            } else if usage?.needsLogin == true {
                // 로그아웃됨: 터미널 대신 여기서 로그인 (브라우저에 승인 화면이 열림)
                ClaudeLoginBody(loggingIn: loggingIn, color: serviceColor(service),
                                onLogin: onLogin, onCancel: onCancelLogin)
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

// Obsidian 카드: 로고·이름과 노트 그래프
struct GraphCard: View {
    let graph: NoteGraph?
    let galaxy: NoteGalaxy?
    let error: String?
    let clickable: Bool
    @State private var spread = false
    @State private var galaxyReady = false
    @State private var galaxyFailed: NoteGalaxy?       // 은하를 못 띄우면 원래 그래프로 돌아감
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var showGalaxy: Bool { galaxy != nil && galaxy != galaxyFailed }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ServiceLogo(service: "Obsidian", size: 15)
                Text("Obsidian").font(.system(size: 12, weight: .bold)).lineLimit(1)
            }
            if showGalaxy {
                Spacer(minLength: 0)
            } else if let graph {
                Canvas { c, size in
                    // 점이 가장자리에서 잘리지 않게 3pt 안쪽에 그림
                    func at(_ n: NoteGraph.Node) -> CGPoint {
                        CGPoint(x: 3 + n.x * (size.width - 6), y: 3 + n.y * (size.height - 6))
                    }
                    var lines = Path()
                    for e in graph.edges { lines.move(to: at(graph.nodes[e[0]])); lines.addLine(to: at(graph.nodes[e[1]])) }
                    c.stroke(lines, with: .color(.white.opacity(0.2)), lineWidth: 0.7)
                    for n in graph.nodes {
                        let p = at(n), r = n.radius
                        c.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                               with: .color(n.main ? serviceColor("Obsidian") : Color(red: 0.79, green: 0.79, blue: 0.82)))
                    }
                }
                .scaleEffect(spread || reduceMotion ? 1 : 0.8)      // 펼칠 때 한 번만 살짝 퍼짐
                .onAppear { withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) { spread = true } }
                .accessibilityLabel("노트 연결 그래프")
            } else {
                Spacer(minLength: 0)
                Text(error ?? "불러오는 중…").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).lineLimit(3)
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if let galaxy, showGalaxy {      // 카드 전체를 은하로 채우고 이름은 그 위에
                GalaxyView(galaxy: galaxy) { ok in
                    if ok { withAnimation(.easeOut(duration: 0.35)) { galaxyReady = true } } else { galaxyFailed = galaxy }
                }
                .opacity(galaxyReady ? 1 : 0)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .allowsHitTesting(false)       // 누르면 카드가 받아서 Obsidian을 엶
                .accessibilityLabel("노트 은하")
            }
        }
        .modifier(HoverCard(color: serviceColor("Obsidian"), enabled: clickable))
    }
}

/// 은하를 그리는 웹 화면. 카드가 보일 때만 있고 노치가 닫히면 사라짐. 인터넷 연결은 막아 둠
struct GalaxyView: NSViewRepresentable {
    let galaxy: NoteGalaxy
    let onState: (Bool) -> Void

    /// 노치에서는 은하가 뿌옇고 밝아서, 배경을 검게 누르고(16%) 노출을 32% 낮춤 (사용자가 고른 4단계). Obsidian 안의 은하는 그대로
    private static let page = """
    <!doctype html><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
    <style>html,body,#g{margin:0;width:100%;height:100%;overflow:hidden;background:#040406}
    #g>*{display:none!important}#g>.ng-c{display:block!important;width:100%;height:100%;filter:url(#dim)}</style><div id="g"></div>
    <svg width="0" height="0" style="position:absolute"><filter id="dim" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
    <feComponentTransfer><feFuncR type="linear" slope="1.1905" intercept="-.1905"/><feFuncG type="linear" slope="1.1905" intercept="-.1905"/><feFuncB type="linear" slope="1.1905" intercept="-.1905"/></feComponentTransfer>
    <feComponentTransfer><feFuncR type="gamma" amplitude=".68" exponent="1.45"/><feFuncG type="gamma" amplitude=".68" exponent="1.45"/><feFuncB type="gamma" amplitude=".68" exponent="1.45"/></feComponentTransfer>
    </filter></svg>
    """

    final class PassThroughWebView: WKWebView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var shown: NoteGalaxy?
        var onState: (Bool) -> Void = { _ in }
        var allowNext = false        // 앱이 직접 띄우는 화면 한 번만 통과
        private var ruled = false, closed = false
        /// 모든 주소를 막는 규칙을 붙인 뒤에만 띄움. 규칙을 못 만들면 은하 대신 평소의 연결 그림을 씀
        func load(_ g: NoteGalaxy, in v: WKWebView) {
            guard g != shown else { return }
            shown = g
            if ruled { show(g, in: v); return }
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "galaxy-offline",
                encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#) { [weak self, weak v] list, _ in
                guard let self, let v, !self.closed else { return }
                guard let list else { Log.write("obsidian galaxy rules failed"); self.onState(false); return }
                if !self.ruled { self.ruled = true; v.configuration.userContentController.add(list) }
                if let now = self.shown { self.show(now, in: v) }
            }
        }
        func close() { closed = true; allowNext = true }
        private func show(_ g: NoteGalaxy, in v: WKWebView) {
            let c = v.configuration.userContentController
            c.removeAllUserScripts()
            c.addUserScript(WKUserScript(source: g.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            allowNext = true
            v.loadHTMLString(GalaxyView.page, baseURL: nil)
        }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            let s = m.body as? String ?? ""
            Log.write("obsidian galaxy \(s.prefix(120))")
            onState(s.hasPrefix("ready"))
        }
        /// 앱이 띄운 화면 말고는 어디로도 이동하지 못하게 막음 (주소에 노트 이름을 붙여 밖으로 내보내는 길 차단)
        func webView(_ v: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let ok = allowNext && a.targetFrame?.isMainFrame == true && a.request.url?.absoluteString == "about:blank"
            if ok { allowNext = false }
            if !ok { Log.write("obsidian galaxy navigation blocked") }
            decisionHandler(ok ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ v: WKWebView) { Log.write("obsidian galaxy terminated"); onState(false) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    /// CSP와 이동 차단만으로는 WebRTC와 사전 연결(preconnect)이 새어 나감(실제로 시험해 확인).
    /// WebRTC는 여기서, 사전 연결은 Coordinator의 차단 규칙으로 막음
    static func offlineConfiguration() -> WKWebViewConfiguration {
        let conf = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        // 모든 연결을 아무것도 없는 내 맥의 9번 포트로 보냄 → 어디에도 닿지 못함
        store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: 9))]
        conf.websiteDataStore = store
        NISafeSet(conf.preferences, "peerConnectionEnabled", false)      // 공개된 설정이 없어 이름으로 끔
        return conf
    }
    func makeNSView(context: Context) -> WKWebView {
        let conf = Self.offlineConfiguration()
        conf.userContentController.add(context.coordinator, name: "galaxy")
        let v = PassThroughWebView(frame: .zero, configuration: conf)
        v.navigationDelegate = context.coordinator
        v.underPageBackgroundColor = .clear
        return v
    }
    func updateNSView(_ v: WKWebView, context: Context) {
        context.coordinator.onState = onState
        context.coordinator.load(galaxy, in: v)
    }
    static func dismantleNSView(_ v: WKWebView, coordinator: Coordinator) {
        v.configuration.userContentController.removeScriptMessageHandler(forName: "galaxy")
        v.stopLoading()
        coordinator.close()
        v.loadHTMLString("", baseURL: nil)
    }
}

// Claude 카드가 로그아웃됐을 때의 내용: 위에 상태와 설명, 맨 아래 넓은 버튼
struct ClaudeLoginBody: View {
    let loggingIn: Bool
    let color: Color
    let onLogin: () -> Void
    let onCancel: () -> Void

    var body: some View {
        Text(loggingIn ? "브라우저에서 승인 기다리는 중…" : "로그아웃됨")
            .font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .padding(.top, 2)
        Text(loggingIn ? "승인하면 자동으로 바뀌어요" : "다시 로그인하면 사용량이 보여요")
            .font(.system(size: 9)).foregroundStyle(.white.opacity(0.5)).lineLimit(2)
        Spacer(minLength: 0)
        Button(action: loggingIn ? onCancel : onLogin) {
            Text(loggingIn ? "취소" : "로그인").font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity).padding(.vertical, 6)
                .background(loggingIn ? .white.opacity(0.12) : color.opacity(0.45), in: Capsule())
        }.buttonStyle(.plain)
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
        .card()
    }
}

// MARK: 배터리 위젯

struct BatteryWidget: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        // 기기마다 같은 너비의 칸을 주고 그 가운데에 고리를 놓음 → 가운데 정렬로 양옆까지 고르게 채움
        HStack(spacing: 0) {
            ForEach(model.batteries) { b in
                BatteryRing(device: b, size: 42)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 음악 칸처럼 마우스를 올리면 살짝 커지고, 누르면 시스템 설정 → 블루투스를 연다
        // 색은 블루투스 파랑: 고리의 초록(충전)·빨강(부족)과 겹치지 않게
        .modifier(HoverCard(color: Color(red: 0.04, green: 0.52, blue: 1.0), enabled: !model.editing))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !model.editing, let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") else { return }
            model.stage = .closed
            NSWorkspace.shared.open(url)
        }
        .help("눌러서 블루투스 설정 열기")
    }
}

/// 애플 배터리 위젯처럼: 기기 아이콘을 고리가 감싸고, 고리 길이 = 남은 양, 색 = 상태 (글자 없음)
///   일반: 흰색 · 20% 이하: 빨강 · 충전 중: 초록 + 번개 (전원만 연결돼 충전을 멈췄으면 초록 + 플러그)
struct BatteryRing: View {
    static let green = Color(red: 0.30, green: 0.85, blue: 0.39)
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)
    let device: BatteryDevice
    var size: CGFloat = 44
    var body: some View {
        let line = size * 0.1
        let pct = Double(device.ringPercent) / 100
        ZStack {
            Circle().stroke(.white.opacity(0.14), lineWidth: line)
            Circle()
                .trim(from: 0, to: max(pct, 0.02))
                .stroke(device.powered ? Self.green : (device.isLow ? Self.red : .white), style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))                       // 12시 방향에서 시작해 시계 방향
                .animation(.easeInOut(duration: 0.4), value: device.ringPercent)
            Image(systemName: device.symbol).font(.system(size: size * 0.38))
            if device.powered {                                   // 충전 표시: 고리 위쪽 가운데
                Image(systemName: device.charging ? "bolt.fill" : "powerplug.fill")
                    .font(.system(size: size * 0.2, weight: .bold))
                    .foregroundStyle(Self.green)
                    .padding(2)
                    .background(Circle().fill(.black))
                    .offset(y: -size / 2)
            }
        }
        .frame(width: size, height: size)
        .help(device.tooltip)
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
                    .card(10, fill: .white.opacity(0.12), interactive: true)
            }.buttonStyle(.plain).help("앱 추가")
            if model.apps.isEmpty {
                Text("+를 눌러 자주 쓰는 앱을 추가해 주세요 · 우클릭하면 제거")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .card()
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
                    SeekBar(model: model, song: n).id(n.title)      // 곡이 바뀌면 잡고 있던 것도 취소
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

/// 누르거나 끌어서 곡 위치를 옮기는 재생 바. 바가 얇아서 누르는 영역만 위아래로 넓힘
struct SeekBar: View {
    @ObservedObject var model: IslandModel
    let song: NowPlaying
    @GestureState private var dragged: Double?      // 끄는 중인 위치 0~1
    @State private var hovered = false
    var body: some View {
        let enabled = !model.editing && song.duration > 0
        let value = dragged ?? song.progress(at: model.now)
        ProgressView(value: value).tint(.white).controlSize(.small)
            .overlay {
                GeometryReader { g in
                    let w = max(g.size.width, 1)
                    Circle().fill(.white).frame(width: 10, height: 10)
                        .position(x: min(max(w * value, 5), max(w - 5, 5)), y: g.size.height / 2)
                        .opacity(enabled && (hovered || dragged != nil) ? 1 : 0)
                    Color.clear
                        .frame(width: w, height: 22)
                        .contentShape(Rectangle())
                        .onHover { hovered = $0 }
                        .gesture(DragGesture(minimumDistance: 0)
                            .updating($dragged) { v, s, _ in s = min(max(v.location.x / w, 0), 1) }
                            .onChanged { _ in model.seeking = true }
                            .onEnded { v in
                                model.seeking = false
                                model.seekMusic(to: min(max(v.location.x / w, 0), 1))
                            }, isEnabled: enabled)
                        .position(x: w / 2, y: g.size.height / 2)
                }
            }
            .help("눌러서 재생 위치 옮기기")
            .debugFrame("seek")
    }
}

// MARK: 위젯 편집

struct EditView: View {
    @ObservedObject var model: IslandModel
    @State private var picked: BatteryGroup?      // 배터리 순서에서 옮기려고 고른 종류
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
            batteryOrderRow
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
        .card()
    }

    /// 배터리 위젯 순서: 아이콘을 눌러 고른 뒤 ◀ ▶로 옮김
    var batteryOrderRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "battery.75percent").frame(width: 20)
            Text("배터리 순서").font(.system(size: 12, weight: .medium))
            Spacer()
            HStack(spacing: 4) {
                ForEach(model.batteryOrder, id: \.self) { g in
                    Button { picked = (picked == g) ? nil : g } label: {
                        Image(systemName: g.icon).font(.system(size: 13))
                            .frame(width: 28, height: 26)
                            .background(.white.opacity(picked == g ? 0.28 : 0.08), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .help(g.title)
                }
            }
            Button { if let g = picked { model.moveBattery(g, by: -1) } } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.plain).disabled(picked == nil || model.batteryOrder.first == picked)
            Button { if let g = picked { model.moveBattery(g, by: 1) } } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.plain).disabled(picked == nil || model.batteryOrder.last == picked)
        }
        .frame(height: 40)
        .padding(.horizontal, 12)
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
                Text("한 줄에 3개씩, 최대 9개까지 보여요. 위·아래 화살표로 순서를 바꿀 수 있어요.")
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
                .disabled(model.secretsState != .ready || draft.name.isEmpty || draft.url.isEmpty || draft.valuePath.isEmpty)
            } header: {
                Text("직접 추가 (사용량 API가 있는 아무 서비스)")
            } footer: {
                Text("응답 JSON에서 숫자가 있는 위치를 점(.)으로 이어서 적어 주세요. 배열은 숫자로: data.items.0.credits")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("일반") {
                Toggle("Liquid Glass", isOn: $model.glassOn)
                Toggle("로그인 시 자동 실행", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                if model.secretsState == .blocked {
                    HStack {
                        Text("키체인에서 API 키를 읽지 못했어요. 저장된 키는 그대로 있어요.").font(.caption).foregroundStyle(.orange)
                        Spacer()
                        Button("다시 시도") { model.loadSecrets() }
                    }
                } else if model.secretsSaveFailed {
                    Text("키체인에 저장하지 못했어요. 앱을 끄면 방금 바꾼 키가 사라져요.").font(.caption).foregroundStyle(.orange)
                }
                if model.legacySecretsLeft {
                    Text("예전 키 파일이 암호화되지 않은 채 남아 있어요. 필요한 키를 다시 넣은 뒤 직접 지워 주세요: ~/Library/Application Support/NotchIsland/secrets.json")
                        .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                Text("API 키는 이 맥의 키체인에 암호화해서 저장돼요.")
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
                    .disabled(model.secretsState != .ready)
                    .textFieldStyle(.roundedBorder)
            }
            if id == "Claude" && on && !model.claudeConnected {
                Button("Claude 연결하기 (키체인 허용 창이 1번 떠요)") { model.connectClaude() }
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
        .modifier(CardBackground(shape: Capsule(), fill: .white.opacity(0.1), interactive: true))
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
    let connections = ConnectionWatcher()
    var stickyFull: CGSize = .zero     // 이번에 펼쳐진 동안 가장 컸던 풀 화면 크기

    func applicationDidFinishLaunching(_ note: Notification) {
        let place = Self.currentPlace()
        screenFrame = place?.screen ?? NSRect(x: 0, y: 0, width: 1512, height: 982)   // 화면이 아직 없으면 임시값 (생기면 tick이 고침)
        let notch = place?.notch ?? CGSize(width: 200, height: 32)
        model = IslandModel(notchSize: notch)
        Log.write("launch notch=\(Int(notch.width))x\(Int(notch.height))")

        // 로그인 시 자동 실행은 사용자가 설정에서 직접 켤 때만 (묻지 않고 등록하지 않음)

        panel = IslandPanel(contentRect: panelFrame, styleMask: [.borderless, .nonactivatingPanel],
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
            guard let self else { return e }
            if self.model.stage == .alert, self.islandRect(.alert, pad: 0).contains(NSEvent.mouseLocation) {
                self.model.tapAlert()
                return e
            }
            guard self.model.stage == .minimal,
                  self.islandRect(.minimal, pad: 0).contains(NSEvent.mouseLocation) else { return e }
            self.openFull()
            return e
        }

        // 노치 알림: AI 작업 신호 폴더 감시
        try? FileManager.default.createDirectory(atPath: AgentEvents.dir, withIntermediateDirectories: true)
        model.ingestAgentEvents()
        if let w = DirWatcher(path: AgentEvents.dir, latency: 0.2, handler: { [weak self] in
            MainActor.assumeIsolated { self?.model.ingestAgentEvents() }
        }) { watchers.append(w) }
        // 그 앱이 앞으로 오면(어떤 방법이든) 그 앱의 AI 알림을 지움
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let path = app.bundleURL?.path else { return }
            MainActor.assumeIsolated { self?.model.clearAgentAlerts(appPath: path) }
        }
        // 잠자기 상태 기억 (잠든 동안엔 Claude 토큰을 갱신하지 않음) · 깨면 잠깐 뒤 다시 확인
        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in MacAwake.willSleep() }
        for n in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wsnc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MacAwake.didWake()
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                    MainActor.assumeIsolated { self?.model.refresh("Claude", minInterval: 5) }
                }
            }
        }
        // 화면 구성이 바뀌면(점프 데스크탑 같은 원격 접속, 모니터 연결, 해상도 변경) 노치 자리로 다시 옮김
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followScreen() }
        }
        // 기기 연결 · 충전기
        connections.onBluetoothConnect = { [weak self] name, isAudio in
            MainActor.assumeIsolated { self?.model.bluetoothConnected(name, isAudio: isAudio) }
        }
        connections.onPowerChange = { [weak self] in
            MainActor.assumeIsolated { self?.model.powerChanged() }
        }
        connections.start()
        model.powerChanged()          // 지금 전원 상태를 기억 (알림은 안 띄움)
    }

    // 섬을 놓을 화면과 노치 크기. 노치 있는 화면이 먼저, 없으면(원격 가상 화면 등) 주 화면
    static func currentPlace() -> (screen: NSRect, notch: CGSize)? {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.screens.first else { return nil }
        var notch = CGSize(width: 200, height: 32)
        if screen.safeAreaInsets.top > 0,
           let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notch = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        }
        return (screen.frame, notch)
    }

    var panelFrame: NSRect {
        NSRect(x: screenFrame.midX - panelSize.width / 2, y: screenFrame.maxY - panelSize.height,
               width: panelSize.width, height: panelSize.height)
    }

    // 지금 화면에 맞는 자리인지 보고, 어긋났을 때만 옮김
    func followScreen() {
        guard let place = Self.currentPlace() else { return }     // 전환 중 화면이 하나도 없는 순간은 건너뜀
        screenFrame = place.screen
        if model.notchSize != place.notch { model.notchSize = place.notch }
        guard panel.frame != panelFrame else { return }
        let old = panel.frame
        panel.setFrame(panelFrame, display: true)
        panel.orderFrontRegardless()
        Log.write("screen changed: window \(old) -> \(panel.frame) notch=\(Int(place.notch.width))x\(Int(place.notch.height))")
    }

    func openFull() {
        model.stage = .full
        model.refreshUsage()          // 60초 넘었으면 새로 불러옴
        model.refreshBattery()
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
            followScreen()                    // 화면 변경 알림을 놓쳤거나 맥이 창을 멋대로 옮겼을 때를 위한 안전장치
            model.now = Date()
            // 음악: 노치가 열려 있으면 1초마다, 닫혀 있으면 3초마다
            if model.stage != .closed || sec % 3 == 0 { model.refreshMusic() }
            // 배터리: 노치가 열려 있으면 3초마다(실시간), 닫혀 있으면 화면에 안 보이니 1분마다만 (CPU·메모리 절약)
            if sec % (model.stage == .closed ? 60 : 3) == 0 { model.refreshBattery() }
            // 실시간: 파일 감시가 놓친 것까지 주기적으로 다시 확인
            if sec % 5 == 0  { model.refresh("ChatGPT", minInterval: 4) }    // 내 맥의 파일이라 가벼움
            if sec % 5 == 0  { model.ingestAgentEvents() }   // AI 작업 신호: 폴더 감시가 놓쳤을 때를 위한 안전장치 (빈 폴더라 가벼움)
            if sec % 10 == 0 { model.refresh("Gemini", minInterval: 9) }     // 내 맥의 Antigravity
            if sec % 300 == 0 { model.refresh("Claude", minInterval: 290) }  // 5분마다 (자주 물으면 서버가 거절함)
            if sec % 60 == 0 {                                               // API 잔액형은 1분마다
                for s in model.visibleServices where !IslandModel.services.contains(s) {
                    model.refresh(s, minInterval: 55)
                }
            }
        }

        if debugStage != nil { panel.ignoresMouseEvents = true; return }   // 디버그: 단계 고정
        model.tickAlerts(showing: model.stage == .alert)
        if tickCount % 300 == 0 { model.checkLimits() }    // 5초마다: 초기화 시간이 지나 한도가 풀렸는지
        if model.stage != .full { stickyFull = .zero }     // 코드로 닫았을 때도 기억한 크기 초기화

        switch model.stage {
        case .closed:
            if model.currentAlert != nil { model.stage = .alert }          // 알림이 있으면 먼저 보여줌
            else if islandRect(.closed, pad: 6).contains(m) { model.stage = .minimal }
        case .alert:
            if model.currentAlert == nil { model.stage = .closed }
        case .minimal:
            if !islandRect(.minimal, pad: 14).contains(m) { model.stage = .closed }
        case .full:
            // 편집 화면 전환 등으로 섬이 작아져도, 마우스가 "이번에 펼쳐진 동안 가장 컸던 영역" 안에 있으면 닫지 않음
            let cur = model.size(for: .full)
            stickyFull = CGSize(width: max(stickyFull.width, cur.width), height: max(stickyFull.height, cur.height))
            let r = NSRect(x: screenFrame.midX - stickyFull.width / 2 - 24,
                           y: screenFrame.maxY - stickyFull.height - 24,
                           width: stickyFull.width + 48, height: stickyFull.height + 24)
            if NSEvent.pressedMouseButtons & 1 == 0 { model.seeking = false }
            if NSApp.modalWindow == nil, !model.seeking, !r.contains(m) {
                model.stage = .closed
                model.editing = false
                stickyFull = .zero
                // 혹시 이 앱이 앞으로 나와 있으면(설정·파일 창 없이) 원래 앱에 초점을 돌려줌
                let otherWindowOpen = NSApp.windows.contains { $0.isVisible && $0 !== panel && $0.canBecomeKey }
                if NSApp.isActive && !otherWindowOpen { NSApp.deactivate() }
            }
        }
        // 알림 팝업이 떠 있을 때는 팝업 위에 마우스가 있을 때만 마우스를 받는다.
        // (섬의 창은 팝업보다 훨씬 큰 투명 창이라, 통째로 받으면 그 아래에서 하던 작업의 마우스를 가로챈다)
        let ignore = model.stage == .closed || (model.stage == .alert && !islandRect(.alert, pad: 4).contains(m))
        panel.ignoresMouseEvents = ignore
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

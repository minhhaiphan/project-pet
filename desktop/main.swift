// Pet dự án: a floating desktop pet that shows what every Claude Code session is doing.
// It reads ~/.claude/project-pet/status.json, which the `project-pet` mod writes from
// the pet's home session every few seconds. Build with ./build.sh.

import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Status file

struct PlanWindow: Codable, Hashable {
    let label: String
    let percentUsed: Double
    let resetsIn: String?
}

struct Counts: Codable {
    var needs = 0, failed = 0, working = 0, unread = 0, idle = 0, expensive = 0
}

struct SelfInfo: Codable {
    let model: String
    let isExpensive: Bool
}

struct PetSessionInfo: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let folder: String?
    let state: String
    let model: String?
    let isExpensive: Bool?
    let effort: String?
    let contextPercent: Double?
    let link: String?
    let lastActivityAt: String?
    let isNested: Bool?
}

/** One session's running subagents, as the mod in that session writes them. */
struct AgentFile: Codable {
    struct Session: Codable { let id: String; let title: String; let link: String? }
    struct Agent: Codable { let id: String; let type: String; let description: String; let status: String }
    let updatedAt: String
    let session: Session?
    let agents: [Agent]
}

struct RunningAgent: Identifiable, Equatable {
    let id: String
    let type: String
    let description: String
    let sessionId: String?
    let sessionTitle: String
    let link: String?
}

struct HomeInfo: Codable {
    let id: String
    let link: String
}

struct Status: Codable {
    let home: HomeInfo?
    let version: Int
    let updatedAt: Double
    let mood: String
    let speech: String
    let counts: Counts
    let error: String?
    let plan: [PlanWindow]
    let planNote: String?
    let selfInfo: SelfInfo?
    let sessions: [PetSessionInfo]

    enum CodingKeys: String, CodingKey {
        case home, version, updatedAt, mood, speech, counts, error, plan, planNote, sessions
        case selfInfo = "self"
    }
}

enum Mood: String { case alert, busy, happy, sleep }

/**
 * Where the mod writes: <Claude config folder>/project-pet. Default ~/.claude/project-pet; for another
 * config folder: defaults write local.projectpet.app dataDir /path/to/config/project-pet
 */
let dataDir: URL = {
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--data-dir"), i + 1 < args.count {
        return URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath)
    }
    if let custom = UserDefaults.standard.string(forKey: "dataDir"), !custom.isEmpty {
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/project-pet")
}()
let statusURL = dataDir.appendingPathComponent("status.json")
/** After this long without a new status the pet assumes its home session stopped. */
let staleAfter: TimeInterval = 90

private let isoParsers: [ISO8601DateFormatter] = {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return [fractional, plain]
}()

func parseDate(_ iso: String?) -> Date? {
    guard let iso, !iso.isEmpty else { return nil }
    for parser in isoParsers { if let d = parser.date(from: iso) { return d } }
    return nil
}

func ago(_ date: Date?, now: Date) -> String {
    guard let date else { return "" }
    let s = max(0, Int(now.timeIntervalSince(date)))
    if s < 60 { return "\(s) giây trước" }
    let m = s / 60
    if m < 60 { return "\(m) phút trước" }
    let h = m / 60
    if h < 24 { return "\(h) giờ trước" }
    return "\(h / 24) ngày trước"
}

/** "5-hour limit" → "5 giờ", "Weekly · all models" → "Tuần", "Weekly · Fable" → "Fable". */
func shortLabel(_ label: String) -> String {
    let lower = label.lowercased()
    if lower.contains("5-hour") || lower.contains("5 hour") { return "5 giờ" }
    if lower.hasPrefix("weekly") {
        let rest = label.split(separator: "·", maxSplits: 1).dropFirst().first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return rest.isEmpty || rest.lowercased().contains("all") ? "Tuần" : rest
    }
    return label
}

let stateIcon: [String: String] = [
    "needs_input": "✋", "failed": "❌", "working": "⚙️", "unread": "✅", "idle": "💤",
]
let moodFace: [Mood: String] = [.alert: "🙀", .busy: "😼", .happy: "😸", .sleep: "😴"]

// MARK: - Store

@MainActor
final class PetStore: ObservableObject {
    @Published var status: Status?
    @Published var now = Date()
    @Published var agents: [RunningAgent] = []
    @Published var bumpAt: Date?
    @Published var isHovering = false
    /** Where the critter sits in the floating window (top-left origin), so the panel points at it. */
    var petFrame: CGRect = .zero
    /** The last usage numbers read, kept for when a read fails, and across restarts. */
    @Published var lastPlan: [PlanWindow] = []
    @Published var lastPlanAt: Date?

    private var lastStates: [String: String] = [:]
    private var warnedModels: [String: String] = [:]
    private var isSeeded = false
    private var timer: Timer?

    var isStale: Bool {
        guard let status else { return true }
        return now.timeIntervalSince1970 - status.updatedAt / 1000 > staleAfter
    }

    var mood: Mood {
        guard let status, !isStale else { return .sleep }
        return Mood(rawValue: status.mood) ?? .sleep
    }

    var counts: Counts { isStale ? Counts() : (status?.counts ?? Counts()) }

    /** Usage to show: the newest read, or the last good one when the newest failed. */
    var plan: [PlanWindow] {
        if let fresh = status?.plan, !fresh.isEmpty { return fresh }
        return lastPlan
    }

    /** True when the numbers on screen are not from the latest status. */
    var isPlanOld: Bool { isStale || (status?.plan.isEmpty ?? true) }

    var speech: String {
        guard let status else { return "Chưa có dữ liệu. Gõ /pet home ở một session Claude." }
        if isStale { return "Mất liên lạc với session nhà của pet \(ago(Date(timeIntervalSince1970: status.updatedAt / 1000), now: now))." }
        return status.speech
    }

    /** Hands a request to the pet's home session, which the mod carries out within ~5 s. */
    func send(kind: String, text: String, sessionId: String? = nil, title: String? = nil) -> Bool {
        let inbox = statusURL.deletingLastPathComponent().appendingPathComponent("inbox")
        var body: [String: String] = ["kind": kind, "text": text]
        if let sessionId { body["sessionId"] = sessionId }
        if let title { body["title"] = title }
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))"
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let tmp = inbox.appendingPathComponent(".\(name).tmp")
            try JSONSerialization.data(withJSONObject: body).write(to: tmp)
            try FileManager.default.moveItem(at: tmp, to: inbox.appendingPathComponent("\(name).json"))
            return true
        } catch {
            return false
        }
    }

    func openHome() { openLink(status?.home?.link) }

    func agentCount(for sessionId: String) -> Int { agents.filter { $0.sessionId == sessionId }.count }

    /** Reads the JSON files in <config>/project-pet/agents; a file not refreshed for 90 s is a session that went away. */
    private func loadAgents() {
        let dir = statusURL.deletingLastPathComponent().appendingPathComponent("agents")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var next: [RunningAgent] = []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let file = try? JSONDecoder().decode(AgentFile.self, from: data),
                  let at = parseDate(file.updatedAt), now.timeIntervalSince(at) < 90
            else { continue }
            for a in file.agents {
                next.append(RunningAgent(id: a.id, type: a.type, description: a.description,
                                         sessionId: file.session?.id, sessionTitle: file.session?.title ?? "",
                                         link: file.session?.link))
            }
        }
        next.sort { ($0.sessionTitle, $0.id) < ($1.sessionTitle, $1.id) }
        if next != agents { agents = next }
    }

    func start() {
        if let data = UserDefaults.standard.data(forKey: "lastPlan"),
           let saved = try? JSONDecoder().decode([PlanWindow].self, from: data) {
            lastPlan = saved
            lastPlanAt = UserDefaults.standard.object(forKey: "lastPlanAt") as? Date
        }
        load()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.load() }
        }
    }

    func load() {
        now = Date()
        loadAgents()
        guard let data = try? Data(contentsOf: statusURL),
              let next = try? JSONDecoder().decode(Status.self, from: data)
        else { return } // missing, or caught mid-write: try again next tick
        if next.updatedAt != status?.updatedAt {
            announce(next)
            status = next
            if !next.plan.isEmpty && next.plan != lastPlan {
                lastPlan = next.plan
                lastPlanAt = Date(timeIntervalSince1970: next.updatedAt / 1000)
                UserDefaults.standard.set(try? JSONEncoder().encode(next.plan), forKey: "lastPlan")
                UserDefaults.standard.set(lastPlanAt, forKey: "lastPlanAt")
            }
        }
    }

    /** Notifies about what changed since the last status: done, needs you, failed, expensive model. */
    private func announce(_ next: Status) {
        defer {
            lastStates = Dictionary(next.sessions.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
            isSeeded = true
        }
        guard isSeeded else {
            for s in next.sessions { if let m = s.model { warnedModels[s.id] = m } }
            return
        }
        var events: [(title: String, body: String, link: String?)] = []
        for s in next.sessions {
            let was = lastStates[s.id]
            if let was, was != s.state {
                if s.state == "needs_input" { events.append(("✋ Cần bạn", s.title, s.link)) }
                else if s.state == "failed" { events.append(("❌ Lỗi", s.title, s.link)) }
                else if was == "working" && (s.state == "unread" || s.state == "idle") {
                    events.append(("✅ Xong", s.title, s.link))
                }
            }
            if s.state == "working", let model = s.model, s.isExpensive == true, warnedModels[s.id] != model {
                warnedModels[s.id] = model
                events.append(("💸 Model tốn token", "\(s.title) đang chạy \(model)", s.link))
            }
        }
        guard !events.isEmpty else { return }
        bumpAt = Date()
        for event in events { Notifier.post(title: event.title, body: event.body, link: event.link) }
    }
}

// MARK: - Notifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    static func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = shared
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String, link: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let link { content.userInfo = ["link": link] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let link = response.notification.request.content.userInfo["link"] as? String {
            openLink(link)
        }
        completionHandler()
    }
}

func openLink(_ link: String?) {
    if let link, let url = URL(string: link) {
        NSWorkspace.shared.open(url)
    } else {
        openClaude()
    }
}

func openClaude() {
    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - The pet drawing (original pixel critters; the bear matches the mod's pane)

enum PetSpecies: String, CaseIterable, Identifiable {
    case bear, cat, blob, crab
    var id: String { rawValue }
    var name: String {
        switch self {
        case .bear: "Gấu cam"
        case .cat: "Mèo xám"
        case .blob: "Slime xanh"
        case .crab: "Cua cam"
        }
    }
}

struct PetDrawing: View {
    let mood: Mood
    let time: TimeInterval
    var bumpAt: Date?
    var species: PetSpecies = .bear

    var body: some View {
        Canvas { g, size in
            let scale = min(size.width / 80, size.height / 56)
            g.translateBy(x: (size.width - 80 * scale) / 2, y: size.height - 56 * scale)
            g.scaleBy(x: scale, y: scale)
            drawPet(&g, mood: mood, t: time, bump: bumpAt.map { Date(timeIntervalSinceReferenceDate: time).timeIntervalSince($0) }, species: species)
        }
    }
}

struct PetCanvas: View {
    let mood: Mood
    var bumpAt: Date?
    var species: PetSpecies = .bear
    /** Seconds added to the clock, so several critters do not bob in step. */
    var phase: Double = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
            PetDrawing(mood: mood, time: ctx.date.timeIntervalSinceReferenceDate + phase, bumpAt: bumpAt, species: species)
        }
    }
}

private func hex(_ value: UInt32, _ opacity: Double = 1) -> Color {
    Color(.sRGB,
          red: Double((value >> 16) & 0xFF) / 255,
          green: Double((value >> 8) & 0xFF) / 255,
          blue: Double(value & 0xFF) / 255,
          opacity: opacity)
}

/** A colour that differs between light and dark mode. */
func adaptive(_ light: UInt32, _ dark: UInt32, _ opacity: Double = 1) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let v = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: opacity)
    })
}

func usageColor(_ percent: Double) -> Color {
    percent >= 80 ? hex(0xD94F4F) : percent >= 50 ? hex(0xE0A030) : hex(0x4CAF7A)
}

private func wave(_ t: TimeInterval, period: Double, phase: Double = 0) -> Double {
    0.5 - 0.5 * cos(2 * .pi * (t / period + phase))
}

func drawPet(_ g: inout GraphicsContext, mood: Mood, t: TimeInterval, bump: TimeInterval?, species: PetSpecies = .bear) {
    let bearBody: Color = [.alert: hex(0xE07A5F), .busy: hex(0xE8955E), .happy: hex(0xF0A35E), .sleep: hex(0xC99A73)][mood]!
    let bearFoot: Color = [.alert: hex(0xB85C45), .busy: hex(0xC27445), .happy: hex(0xC9823F), .sleep: hex(0xA67C5B)][mood]!
    let (body, foot, muzzle): (Color, Color, Color) = switch species {
    case .bear: (bearBody, bearFoot, hex(0xF6D7B0, 0.65))
    case .cat: (hex(0x9AA3AD), hex(0x77808A), hex(0xEEF0F2, 0.8))
    case .blob: (hex(0x6CC48B), hex(0x4E9F6B), hex(0xDDF5E5, 0.55))
    case .crab: (hex(0xE4573D), hex(0xB53F2B), .clear)
    }
    let ink = hex(0x2B2420)
    let (period, amp): (Double, Double) = [
        .alert: (0.5, -4), .busy: (0.7, -2), .happy: (1.2, -3), .sleep: (3.0, 1),
    ][mood]!
    var dy = amp * wave(t, period: period)
    if let bump, bump >= 0, bump < 1.6 { dy -= 9 * abs(sin(bump * .pi * 2.5)) * (1 - bump / 1.6) }

    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ c: Color) {
        g.fill(Path(roundedRect: CGRect(x: x, y: y + dy, width: w, height: h), cornerRadius: r), with: .color(c))
    }
    func circle(_ cx: Double, _ cy: Double, _ r: Double, _ c: Color) {
        g.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r + dy, width: 2 * r, height: 2 * r)), with: .color(c))
    }
    func poly(_ points: [(Double, Double)], _ c: Color) {
        var p = Path()
        p.addLines(points.map { CGPoint(x: $0.0, y: $0.1 + dy) })
        p.closeSubpath()
        g.fill(p, with: .color(c))
    }
    func line(_ a: (Double, Double), _ b: (Double, Double), _ c: Color, _ w: Double) {
        var p = Path()
        p.move(to: CGPoint(x: a.0, y: a.1 + dy))
        p.addLine(to: CGPoint(x: b.0, y: b.1 + dy))
        g.stroke(p, with: .color(c), lineWidth: w)
    }

    // Shadow on the ground, which does not bob.
    g.fill(Path(ellipseIn: CGRect(x: 12, y: 51, width: 34, height: 4)), with: .color(.black.opacity(0.12)))

    switch species {
    case .bear:
        rect(10, 9, 9, 11, 2.5, body)
        rect(39, 9, 9, 11, 2.5, body)
        rect(6, 15, 46, 32, 12, body)
    case .cat:
        poly([(7, 24), (11, 5), (23, 16)], body)
        poly([(35, 16), (47, 5), (51, 24)], body)
        poly([(10.5, 18), (12, 9.5), (18, 15)], hex(0xF2A5A0, 0.8))
        poly([(40, 15), (46, 9.5), (47.5, 18)], hex(0xF2A5A0, 0.8))
        rect(6, 15, 46, 32, 12, body)
    case .blob:
        rect(4, 17, 50, 31, 15, body)
        rect(12, 21, 9, 5, 2.5, .white.opacity(0.35))
    case .crab:
        for i in 0..<3 { // three legs a side
            let y = 38.0 + Double(i) * 3.5
            line((14, y), (5, y + 5), foot, 2.2)
            line((44, y), (53, y + 5), foot, 2.2)
        }
        line((13, 31), (7, 21), foot, 3) // arms up to the claws
        line((45, 31), (51, 21), foot, 3)
        circle(6.5, 17, 6, body)
        circle(51.5, 17, 6, body)
        line((6.5, 17), (3, 11), foot, 1.6) // the pincer's slit
        line((51.5, 17), (55, 11), foot, 1.6)
        rect(19.5, 16, 2, 8, 1, foot) // eye stalks
        rect(36.5, 16, 2, 8, 1, foot)
        rect(8, 21, 42, 25, 12, body)
    }
    if species != .crab {
        rect(16, 31, 26, 13, 6.5, muzzle)
    }
    do {
        circle(14, 34, 2.6, hex(0xF28B82, 0.75))
        circle(44, 34, 2.6, hex(0xF28B82, 0.75))
    }
    if species == .cat {
        for (a, b) in [((11.0, 33.0), (2.0, 31.0)), ((11.0, 36.0), (2.0, 37.5)), ((47.0, 33.0), (56.0, 31.0)), ((47.0, 36.0), (56.0, 37.5))] {
            line(a, b, ink.opacity(0.45), 1)
        }
    }

    switch mood {
    case .sleep:
        rect(17, 28, 7, 2, 0, ink)
        rect(34, 28, 7, 2, 0, ink)
    case .happy:
        for x in [17.0, 34.0] {
            var p = Path()
            p.move(to: CGPoint(x: x, y: 30 + dy))
            p.addLine(to: CGPoint(x: x + 3.5, y: 26 + dy))
            p.addLine(to: CGPoint(x: x + 7, y: 30 + dy))
            g.stroke(p, with: .color(ink), lineWidth: 2.2)
        }
    case .alert, .busy:
        let cycle = (t / 3.5).truncatingRemainder(dividingBy: 1)
        let h = cycle > 0.9 && cycle < 0.95 ? 1.0 : 6.0
        rect(18, 24 + (6 - h) / 2, 5, h, 0, ink)
        rect(35, 24 + (6 - h) / 2, 5, h, 0, ink)
    }

    do {
        switch mood {
        case .sleep: rect(27, 35, 4, 1.6, 0, ink)
        case .busy: rect(27, 34, 4, 3, 1, ink)
        case .alert: rect(26, 33, 6, 5, 1.5, ink)
        case .happy:
            var p = Path()
            p.move(to: CGPoint(x: 24.5, y: 33.5 + dy))
            p.addQuadCurve(to: CGPoint(x: 33.5, y: 33.5 + dy), control: CGPoint(x: 29, y: 38 + dy))
            g.stroke(p, with: .color(ink), lineWidth: 2)
        }
    }

    switch species {
    case .bear, .cat:
        rect(13, 44, 10, 7, 3.5, foot)
        rect(35, 44, 10, 7, 3.5, foot)
    case .blob:
        rect(10, 46, 38, 4, 2, foot)
    case .crab:
        break
    }

    // Extras beside the critter.
    switch mood {
    case .sleep:
        for (i, size) in [(0.0, 10.0), (0.5, 13.0)] {
            let phase = (t / 2.6 + i).truncatingRemainder(dividingBy: 1)
            let y = 24 - 18 * phase
            let opacity = sin(phase * .pi)
            g.draw(Text(i == 0 ? "z" : "Z").font(.system(size: size, weight: .bold, design: .monospaced))
                    .foregroundColor(hex(0x8C84A8, opacity)),
                   at: CGPoint(x: i == 0 ? 58 : 67, y: y))
        }
    case .alert:
        let opacity = 0.35 + 0.65 * (1 - wave(t, period: 0.9))
        g.fill(Path(ellipseIn: CGRect(x: 57, y: 5, width: 18, height: 18)), with: .color(hex(0xD94F4F, opacity)))
        g.fill(Path(CGRect(x: 64.5, y: 8, width: 3, height: 8)), with: .color(.white.opacity(opacity)))
        g.fill(Path(CGRect(x: 64.5, y: 18, width: 3, height: 3)), with: .color(.white.opacity(opacity)))
    case .busy:
        for i in 0..<3 {
            let opacity = 0.2 + 0.8 * wave(t, period: 1, phase: -Double(i) * 0.25)
            g.fill(Path(ellipseIn: CGRect(x: 58 + Double(i) * 7 - 2.6, y: 37.4, width: 5.2, height: 5.2)),
                   with: .color(hex(0x6B8AFD, opacity)))
        }
    case .happy:
        for (i, star) in [(0.0, (64.0, 12.0, 6.0)), (0.5, (73.0, 26.0, 3.8))] {
            let opacity = 0.2 + 0.8 * wave(t, period: 1.4, phase: i)
            let (cx, cy, r) = star
            var p = Path()
            p.move(to: CGPoint(x: cx, y: cy - r))
            p.addLine(to: CGPoint(x: cx + r * 0.27, y: cy - r * 0.27))
            p.addLine(to: CGPoint(x: cx + r, y: cy))
            p.addLine(to: CGPoint(x: cx + r * 0.27, y: cy + r * 0.27))
            p.addLine(to: CGPoint(x: cx, y: cy + r))
            p.addLine(to: CGPoint(x: cx - r * 0.27, y: cy + r * 0.27))
            p.addLine(to: CGPoint(x: cx - r, y: cy))
            p.addLine(to: CGPoint(x: cx - r * 0.27, y: cy - r * 0.27))
            p.closeSubpath()
            g.fill(p, with: .color(hex(0xF5C542, opacity)))
        }
    }
}

// MARK: - Floating pet view

struct Badge: View {
    let counts: Counts

    var body: some View {
        let bits = [
            counts.needs + counts.failed > 0 ? "✋\(counts.needs + counts.failed)" : nil,
            counts.working > 0 ? "⚙\(counts.working)" : nil,
            counts.unread > 0 ? "✓\(counts.unread)" : nil,
            counts.expensive > 0 ? "💸\(counts.expensive)" : nil,
        ].compactMap { $0 }
        if !bits.isEmpty {
            Text(bits.joined(separator: " "))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(counts.needs + counts.failed > 0 ? hex(0xD94F4F) : hex(0x2B2420, 0.85)))
                .foregroundColor(.white)
        }
    }
}

struct SpeechBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor).opacity(0.95)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.black.opacity(0.12)))
            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            .frame(maxWidth: 200)
    }
}

struct MeterBar: View {
    let percent: Double
    var height: CGFloat = 4
    var track = Color.secondary.opacity(0.2)

    var body: some View {
        let p = min(100, max(0, percent))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(usageColor(p)).frame(width: max(height, geo.size.width * p / 100))
            }
        }
        .frame(height: height)
    }
}

/** The usage card under the pet's feet: always on screen, no click needed. */
struct FloatingUsage: View {
    let plan: [PlanWindow]
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(plan.prefix(3)), id: \.self) { w in
                HStack(spacing: 5) {
                    Text(shortLabel(w.label)).lineLimit(1).frame(width: 34, alignment: .leading)
                    MeterBar(percent: w.percentUsed, height: 4, track: .white.opacity(0.2)).frame(width: 52)
                    Text("\(Int(w.percentUsed.rounded()))%").frame(width: 30, alignment: .trailing)
                    Text(w.resetsIn.map { "↻ \($0)" } ?? "")
                        .foregroundColor(.white.opacity(0.55)).lineLimit(1)
                        .frame(width: 50, alignment: .leading)
                }
            }
        }
        .font(.system(size: 10, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hex(0x2B2420, 0.82)))
        .opacity(isStale ? 0.5 : 1)
    }
}

struct PetFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

let petWindowSize = CGSize(width: 220, height: 215)

struct FloatingPetView: View {
    @ObservedObject var store: PetStore
    @AppStorage("species") private var species: PetSpecies = .bear

    var body: some View {
        VStack(spacing: 4) {
            Spacer(minLength: 0)
            if store.isHovering || store.mood == .alert {
                SpeechBubble(text: store.speech)
                    .padding(.bottom, 14) // the badge sits above the pet's head
                    .transition(.opacity)
            }
            HStack(alignment: .bottom, spacing: 0) {
                helpers(at: [0, 2])
                ZStack(alignment: .top) {
                    PetCanvas(mood: store.mood, bumpAt: store.bumpAt, species: species)
                        .frame(width: 104, height: 73)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: PetFrameKey.self, value: g.frame(in: .global))
                        })
                    // Above the head, so it never hides the "!", the z's or the stars beside the pet.
                    Badge(counts: store.counts)
                        .offset(x: 20, y: -16)
                }
                helpers(at: [1, 3])
            }
            if !store.plan.isEmpty {
                FloatingUsage(plan: store.plan, isStale: store.isPlanOld)
            } else if store.status != nil {
                Text("Usage: đang chờ đọc được…")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.75))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hex(0x2B2420, 0.82)))
            }
        }
        .frame(width: petWindowSize.width, height: petWindowSize.height, alignment: .bottom)
        .onPreferenceChange(PetFrameKey.self) { frame in
            MainActor.assumeIsolated { store.petFrame = frame }
        }
        .onHover { store.isHovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: store.isHovering)
        .animation(.spring(duration: 0.35), value: store.agents.map(\.id))
    }

    /** Up to four small critters, one per running subagent, two on each side; a fifth and on is "+N". */
    private func helpers(at slots: [Int]) -> some View {
        let agents = store.agents
        return VStack(spacing: 2) {
            ForEach(slots, id: \.self) { slot in
                if slot == 3 && agents.count > 4 {
                    Text("+\(agents.count - 3)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 20)
                        .background(Capsule().fill(hex(0x2B2420, 0.82)))
                        .frame(width: 44, height: 31)
                        .help(agents.dropFirst(3).map { "\($0.description) · \($0.sessionTitle)" }.joined(separator: "\n"))
                } else if slot < agents.count {
                    let agent = agents[slot]
                    PetCanvas(mood: .busy, species: species, phase: Double(slot) * 0.37 + 0.2)
                        .frame(width: 44, height: 31)
                        .help("\(agent.description) (\(agent.type)) · \(agent.sessionTitle)")
                        .onTapGesture { openLink(agent.link) }
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .frame(width: 50, alignment: .bottom)
    }
}

// MARK: - Panel (click the pet)

/** Usage in one thin strip: a small column per limit. */
struct UsageStrip: View {
    let plan: [PlanWindow]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(plan, id: \.self) { w in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(shortLabel(w.label)).foregroundColor(.secondary).lineLimit(1)
                        Spacer(minLength: 2)
                        Text("\(Int(w.percentUsed.rounded()))%").fontWeight(.semibold)
                    }
                    MeterBar(percent: w.percentUsed, height: 4)
                    Text(w.resetsIn.map { "↻ \($0)" } ?? " ")
                        .font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .help(w.label + (w.resetsIn.map { ", reset sau \($0)" } ?? ""))
            }
        }
        .font(.system(size: 10.5))
        .monospacedDigit()
    }
}

struct ModelBadge: View {
    let session: PetSessionInfo
    var showsEffort = true

    var body: some View {
        if let model = session.model {
            let costly = session.isExpensive == true
            Text((costly ? "💸 " : "") + model + (showsEffort ? session.effort.map { " · \($0)" } ?? "" : ""))
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(costly ? adaptive(0xF3B26B, 0xF3B26B, 0.22) : adaptive(0x4CAF7A, 0x4CAF7A, 0.2)))
                .foregroundColor(costly ? adaptive(0xA0521C, 0xF5B980) : adaptive(0x2E7D52, 0x86D9A9))
        }
    }
}

struct SessionRow: View {
    static let fullHeight: CGFloat = 38
    static let compactHeight: CGFloat = 22

    let session: PetSessionInfo
    let now: Date
    /** One line, for the idle list: title, when, model. */
    var isCompact = false
    /** Subagents running in it now. */
    var agents = 0

    var body: some View {
        Button {
            openLink(session.link)
        } label: {
            Group {
                if isCompact {
                    HStack(spacing: 6) {
                        icon
                        Text(session.title).font(.system(size: 12)).lineLimit(1)
                        if agents > 0 { Text("🐣\(agents)").font(.system(size: 10.5)).fixedSize() }
                        Spacer(minLength: 4)
                        Text(ago(parseDate(session.lastActivityAt), now: now))
                            .font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1).fixedSize()
                        ModelBadge(session: session, showsEffort: false)
                    }
                } else {
                    HStack(alignment: .top, spacing: 6) {
                        icon
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                            Text([session.folder ?? "", ago(parseDate(session.lastActivityAt), now: now),
                                  session.contextPercent.map { "context \(Int($0))%" } ?? "",
                                  agents > 0 ? "🐣 \(agents) subagent" : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        ModelBadge(session: session)
                    }
                }
            }
            .padding(.horizontal, 4)
            .frame(height: isCompact ? Self.compactHeight : Self.fullHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(session.link == nil ? "Mở Claude" : "Mở session này trong Claude")
    }

    private var icon: some View {
        Text((session.isNested == true ? "↳" : "") + (stateIcon[session.state] ?? "•"))
            .font(.system(size: isCompact ? 11 : 12.5))
            .frame(minWidth: 18, alignment: .leading)
    }
}

let sectionHeaderHeight: CGFloat = 20
let sectionSpacing: CGFloat = 8

struct PanelView: View {
    @ObservedObject var store: PetStore
    /** False only for a snapshot: an image renderer leaves a ScrollView blank. */
    var scrolls = true
    @AppStorage("showIdle") private var showIdle = true
    @AppStorage("species") private var species: PetSpecies = .bear
    @State private var draft = ""
    @State private var composeKind = "chat"
    @State private var sentNote: String?
    @State private var startsAtLogin = SMAppService.mainApp.status == .enabled
    private let maxListHeight: CGFloat = 480

    var body: some View {
        let now = store.now
        let sessions = store.status?.sessions ?? []
        let needs = sessions.filter { $0.state == "needs_input" || $0.state == "failed" }
        let working = sessions.filter { $0.state == "working" }
        let unread = sessions.filter { $0.state == "unread" }
        let idle = sessions.filter { !["needs_input", "failed", "working", "unread"].contains($0.state) }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PetDrawing(mood: store.mood, time: 0, species: species).frame(width: 44, height: 31)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.speech).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    Text(headerLine(sessions: sessions, now: now))
                        .font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(1)
                }
            }

            if store.isStale {
                Text("Pet đọc trạng thái từ session \"nhà\" của nó trong Claude. Mở app Claude; nếu session nhà đã bị xoá, gõ /pet home ở một session khác.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = store.status?.error {
                Text("Lỗi: \(error)").font(.system(size: 11)).foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !store.plan.isEmpty {
                UsageStrip(plan: store.plan)
                    .opacity(store.isPlanOld ? 0.6 : 1)
                if store.isPlanOld, let at = store.lastPlanAt {
                    Text("Usage: số liệu từ \(ago(at, now: now)), chưa đọc lại được.")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            } else if store.status?.planNote != nil {
                Text("Usage: Claude tạm chưa trả số liệu hạn mức. Pet tự thử lại mỗi 15 giây.")
                    .font(.system(size: 10.5)).foregroundColor(.secondary).lineLimit(2)
            }
            if let me = store.status?.selfInfo, me.isExpensive {
                Text("💸 Session của pet đang chạy \(me.model): chat với pet thì Sonnet là đủ.")
                    .font(.system(size: 10.5)).foregroundColor(adaptive(0xA0521C, 0xF5B980)).lineLimit(1)
            }

            Divider()

            scrollable(height: listHeight(needs: needs.count, working: working.count, unread: unread.count,
                                          idle: idle.count, showsEmptyNote: sessions.isEmpty && !store.isStale)) {
                VStack(alignment: .leading, spacing: sectionSpacing) {
                    section("Cần bạn", needs)
                    section("Đang chạy", working)
                    section("Vừa xong", unread)
                    if !idle.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                showIdle.toggle()
                            } label: {
                                Text((showIdle ? "▾ " : "▸ ") + "Đang rảnh (\(idle.count))")
                                    .font(.system(size: 11.5, weight: .semibold)).foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: sectionHeaderHeight, maxHeight: sectionHeaderHeight, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if showIdle { ForEach(idle) { SessionRow(session: $0, now: now, isCompact: true, agents: store.agentCount(for: $0.id)) } }
                        }
                    }
                    if sessions.isEmpty && !store.isStale {
                        Text("Chưa có session nào khác đang mở.").font(.system(size: 12)).foregroundColor(.secondary)
                            .frame(height: sectionHeaderHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            composer
            HStack {
                Button("💬 Chat với pet") { store.openHome() }
                    .help("Mở session nhà của pet trong Claude để chat tiếp")
                Menu("🐾 Đổi pet") {
                    ForEach(PetSpecies.allCases) { kind in
                        Button((kind == species ? "✓ " : "") + kind.name) { species = kind }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Toggle("Mở cùng máy", isOn: $startsAtLogin)
                    .toggleStyle(.checkbox)
                    .onChange(of: startsAtLogin) { _, on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            startsAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Spacer()
                Button("Thoát") { NSApp.terminate(nil) }
            }
            .font(.system(size: 12))
        }
        .padding(14)
        .frame(width: 420)
    }

    /** Ask the pet, or have it start a new session: the mod in its home session does it. */
    private var composer: some View {
        let canSend = !store.isStale && store.status?.home != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("", selection: $composeKind) {
                    Text("Hỏi pet").tag("chat")
                    Text("Phiên mới").tag("new")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                TextField(composeKind == "chat" ? "Nhắn cho pet… (Enter để gửi)" : "Việc cho phiên mới, ghi kèm thư mục nếu cần…",
                          text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendDraft)
                    .disabled(!canSend)
                Button("Gửi", action: sendDraft).disabled(!canSend || draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let sentNote {
                HStack(spacing: 6) {
                    Text(sentNote).font(.system(size: 10.5)).foregroundColor(.secondary)
                    Button("Xem trả lời") { store.openHome() }.buttonStyle(.link).font(.system(size: 10.5))
                }
            } else if !canSend {
                Text("Cần session nhà của pet đang mở trong Claude để gửi.").font(.system(size: 10.5)).foregroundColor(.secondary)
            }
        }
        .font(.system(size: 12))
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if store.send(kind: composeKind, text: text) {
            draft = ""
            sentNote = composeKind == "chat"
                ? "Đã gửi cho pet. Trả lời hiện trong session của pet."
                : "Đã nhờ pet tạo phiên mới; phiên mới sẽ hiện trong danh sách."
        } else {
            sentNote = "Không ghi được yêu cầu vào ~/.claude/project-pet/inbox."
        }
    }

    /** "Cập nhật 3 giây trước · 10 dự án". */
    private func headerLine(sessions: [PetSessionInfo], now: Date) -> String {
        guard let status = store.status else { return "" }
        return "Cập nhật \(ago(Date(timeIntervalSince1970: status.updatedAt / 1000), now: now)) · \(sessions.count) dự án"
    }

    /** The list's height from its rows, which all have fixed heights. */
    private func listHeight(needs: Int, working: Int, unread: Int, idle: Int, showsEmptyNote: Bool) -> CGFloat {
        var blocks: [CGFloat] = []
        for n in [needs, working, unread] where n > 0 {
            blocks.append(sectionHeaderHeight + CGFloat(n) * SessionRow.fullHeight)
        }
        if idle > 0 { blocks.append(sectionHeaderHeight + (showIdle ? CGFloat(idle) * SessionRow.compactHeight : 0)) }
        if showsEmptyNote { blocks.append(sectionHeaderHeight) }
        return blocks.reduce(0, +) + CGFloat(max(0, blocks.count - 1)) * sectionSpacing + 2
    }

    /** The project list grows with its rows up to maxListHeight, then scrolls. */
    @ViewBuilder
    private func scrollable<Content: View>(height: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        if scrolls {
            ScrollView {
                content().padding(.trailing, 12) // room for the scroller, so it never covers a model badge
            }
            .frame(height: min(max(height, sectionHeaderHeight), maxListHeight))
        } else {
            content()
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ rows: [PetSessionInfo]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(title) (\(rows.count))").font(.system(size: 11.5, weight: .semibold))
                    .frame(height: sectionHeaderHeight, alignment: .leading)
                ForEach(rows) { SessionRow(session: $0, now: store.now, agents: store.agentCount(for: $0.id)) }
            }
        }
    }
}

// MARK: - Window plumbing

/** Hosts the pet: a press without a drag opens the panel, a drag moves the window. */
final class PetHostingView: NSHostingView<FloatingPetView> {
    var onClick: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?
    var onMoved: (() -> Void)?
    private var pressAt: NSPoint?
    private var windowAtPress: NSPoint?
    private var isDragging = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressAt = NSEvent.mouseLocation
        windowAtPress = window?.frame.origin
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressAt, let windowAtPress, let window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - pressAt.x, dy = now.y - pressAt.y
        if !isDragging && hypot(dx, dy) < 3 { return }
        isDragging = true
        window.setFrameOrigin(NSPoint(x: windowAtPress.x + dx, y: windowAtPress.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging { onMoved?() } else { onClick?() }
        pressAt = nil
        isDragging = false
    }

    override func rightMouseDown(with event: NSEvent) { onMenu?(event) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = PetStore()
    var panel: NSPanel!
    var hosting: PetHostingView!
    let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.setUp()
        store.start()

        hosting = PetHostingView(rootView: FloatingPetView(store: store))
        hosting.frame = NSRect(origin: .zero, size: petWindowSize)
        hosting.onClick = { [weak self] in self?.togglePanel() }
        hosting.onMenu = { [weak self] event in self?.showMenu(event) }
        hosting.onMoved = { [weak self] in self?.saveOrigin() }

        panel = NSPanel(contentRect: hosting.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.setFrameOrigin(savedOrigin())
        panel.orderFrontRegardless()

        popover.behavior = .transient
        let controller = NSHostingController(rootView: PanelView(store: store))
        controller.sizingOptions = [.preferredContentSize] // the popover follows the list's height
        popover.contentViewController = controller

        // For checking the real panel: open ProjectPet.app --args --show-panel
        if CommandLine.arguments.contains("--show-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.togglePanel() }
        }
    }

    private func savedOrigin() -> NSPoint {
        let d = UserDefaults.standard
        if d.object(forKey: "originX") != nil {
            let p = NSPoint(x: d.double(forKey: "originX"), y: d.double(forKey: "originY"))
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -40, dy: -40).contains(p) }) { return p }
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        return NSPoint(x: screen.maxX - petWindowSize.width - 20, y: screen.minY + 8)
    }

    private func saveOrigin() {
        UserDefaults.standard.set(panel.frame.origin.x, forKey: "originX")
        UserDefaults.standard.set(panel.frame.origin.y, forKey: "originY")
    }

    private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        store.load()
        NSApp.activate()
        // Point at the critter's head, not the empty space above it. petFrame has a top-left origin.
        let height = hosting.bounds.height
        let pet = store.petFrame == .zero
            ? CGRect(x: (petWindowSize.width - 104) / 2, y: height - 140, width: 104, height: 73)
            : store.petFrame
        let headTop = pet.minY - 18 // the badge sits 16pt above the critter's frame
        let anchor = hosting.isFlipped
            ? NSRect(x: pet.minX, y: headTop, width: pet.width, height: 4)
            : NSRect(x: pet.minX, y: height - headTop - 4, width: pet.width, height: 4)
        popover.show(relativeTo: anchor, of: hosting, preferredEdge: hosting.isFlipped ? .minY : .maxY)
    }

    private func showMenu(_ event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Mở danh sách dự án", action: #selector(menuPanel), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Mở chat với pet", action: #selector(menuChat), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Mở Claude", action: #selector(menuClaude), keyEquivalent: "").target = self
        let speciesMenu = NSMenu()
        let current = PetSpecies(rawValue: UserDefaults.standard.string(forKey: "species") ?? "") ?? .bear
        for kind in PetSpecies.allCases {
            let item = speciesMenu.addItem(withTitle: kind.name, action: #selector(menuSpecies(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            item.state = kind == current ? .on : .off
        }
        let speciesItem = menu.addItem(withTitle: "Chọn pet", action: nil, keyEquivalent: "")
        menu.setSubmenu(speciesMenu, for: speciesItem)
        menu.addItem(withTitle: "Đưa pet về góc màn hình", action: #selector(menuReset), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Thoát Pet dự án", action: #selector(menuQuit), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: hosting)
    }

    @objc private func menuPanel() { togglePanel() }
    @objc private func menuClaude() { openClaude() }
    @objc private func menuChat() { store.openHome() }
    @objc private func menuSpecies(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String { UserDefaults.standard.set(raw, forKey: "species") }
    }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuReset() {
        UserDefaults.standard.removeObject(forKey: "originX")
        panel.setFrameOrigin(savedOrigin())
        saveOrigin()
    }
}

// MARK: - Snapshot mode, for checking the drawing without a screen: ProjectPet --snapshot out.png

@MainActor
func renderSnapshot(to path: String, dark: Bool) {
    let store = PetStore()
    store.load()
    let view = HStack(alignment: .top, spacing: 16) {
        VStack(spacing: 10) {
            ForEach(PetSpecies.allCases) { kind in
                HStack(spacing: 2) {
                    ForEach([Mood.sleep, .busy, .happy, .alert], id: \.self) { mood in
                        PetDrawing(mood: mood, time: 1.3, species: kind).frame(width: 78, height: 55)
                    }
                    Text(kind.name).font(.system(size: 10)).foregroundColor(.secondary).frame(width: 70)
                }
            }
            VStack(spacing: 4) {
                SpeechBubble(text: store.speech).padding(.bottom, 14)
                ZStack(alignment: .top) {
                    PetDrawing(mood: store.mood, time: 0.4).frame(width: 104, height: 73)
                    Badge(counts: store.counts).offset(x: 20, y: -16)
                }
                if !store.plan.isEmpty {
                    FloatingUsage(plan: store.plan, isStale: store.isPlanOld)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(hex(0x1E2A3A)))
        }
        .padding(12)
        PanelView(store: store, scrolls: false)
            .background(Color(nsColor: .windowBackgroundColor))
    }
    .padding(12)
    .background(Color(nsColor: .underPageBackgroundColor))
    .environment(\.colorScheme, dark ? .dark : .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    var rendered: NSImage?
    NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { rendered = renderer.nsImage }
    guard let image = rendered,
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:])
    else {
        FileHandle.standardError.write("render failed\n".data(using: .utf8)!)
        exit(1)
    }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

/** The app and plugin icon: the bear, happy, on a warm rounded square (macOS icon grid). */
@MainActor
func renderIcon(to path: String, size: CGFloat) {
    let view = ZStack {
        RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .fill(LinearGradient(colors: [hex(0xFFF4E6), hex(0xF5D3AE)], startPoint: .top, endPoint: .bottom))
            .frame(width: size * 0.8, height: size * 0.8)
            .shadow(color: .black.opacity(0.18), radius: size * 0.012, y: size * 0.01)
        PetDrawing(mood: .happy, time: 1.3, species: .bear)
            .frame(width: size * 0.62, height: size * 0.434)
            .offset(y: size * 0.03)
    }
    .frame(width: size, height: size)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    guard let cg = renderer.cgImage,
          let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    else { return }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

// MARK: - Entry

let arguments = CommandLine.arguments
if UserDefaults.standard.string(forKey: "species") == "clawd" { // renamed in 0.2
    UserDefaults.standard.set(PetSpecies.crab.rawValue, forKey: "species")
}
if let i = arguments.firstIndex(of: "--icon"), i + 1 < arguments.count {
    let size = arguments.firstIndex(of: "--size").flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil } ?? 1024
    MainActor.assumeIsolated { renderIcon(to: arguments[i + 1], size: size) }
    exit(0)
}
if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
    MainActor.assumeIsolated { renderSnapshot(to: arguments[i + 1], dark: arguments.contains("--dark")) }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()

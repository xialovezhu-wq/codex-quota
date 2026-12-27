import Foundation
import SwiftUI

struct StudyTimerSnapshot: Decodable, Sendable {
    private static let maxExactMs: Int64 = 9_007_199_254_740_991 // Number.MAX_SAFE_INTEGER in the source page.
    struct Display: Decodable, Sendable {
        enum Phase: String, Decodable { case idle, running, choosing, paused, vocabulary, review }
        let online: Bool
        let phase: Phase
        let kind, subject, timerMode: String
        let clockMs, primaryMs, targetMs, previewUntilMs: Int64
    }

    // Older, already-open pages publish net study time but no countdown target.
    struct Active: Decodable, Sendable {
        let subject: String?
        let running: Bool
        let studyMs: Double
    }

    let schema: String
    let exportedAt: Date
    let display: Display?
    let active: Active?

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let stamp = try decoder.singleValueContainer().decode(String.self)
            let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            return try fractional.parse(stamp)
        }
        return try decoder.decode(Self.self, from: data)
    }

    func reading(at now: Date) -> StudyTimerReading {
        let nowMs = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
        let age = nowMs - Int64((exportedAt.timeIntervalSince1970 * 1_000).rounded())
        // The writer heartbeats every 30 s. Allow background tab throttling and sleep/wake.
        guard schema == "left_screen_study_timer_guardian_v1", (-2_000..<120_000).contains(age)
        else { return .unavailable }
        let delta = max(0, age)
        guard let display else {
            guard let active else { return StudyTimerReading(status: "No active session") }
            guard (0...Double(Self.maxExactMs)).contains(active.studyMs) else { return .unavailable }
            let ms = Int64(active.studyMs) + (active.running ? delta : 0)
            return StudyTimerReading(subject: active.subject ?? "", status: active.running ? "Focus" : "Paused",
                                     label: "Elapsed", milliseconds: ms, ticking: active.running)
        }
        guard display.online, [display.clockMs, display.primaryMs, display.targetMs].allSatisfy({
            (0...Self.maxExactMs).contains($0)
        }) else { return .unavailable }
        let meal = display.kind == "meal"
        let subject = meal ? "meal" : display.subject
        let countdown = display.timerMode == "countdown"
        let phase = display.phase
        let running = phase == .running
        let advance = running ? delta : 0
        let preview = phase == .idle && display.previewUntilMs > nowMs
        let status: String
        switch phase {
        case .idle: status = preview ? "Time up" : "Idle"
        case .running: status = countdown ? "Countdown" : "Running"
        case .paused, .choosing: status = "Paused"
        case .review: status = "Review"
        case .vocabulary:
            return StudyTimerReading(subject: "english", status: "Vocabulary", label: "Vocab",
                                     milliseconds: display.clockMs + delta, ticking: true)
        }
        if countdown {
            let remaining = phase == .idle && !preview ? display.targetMs : max(0, display.clockMs - advance)
            let used = display.primaryMs + min(advance, display.clockMs)
            return StudyTimerReading(subject: subject, status: status, label: phase == .idle && !preview ? "Target" : " left",
                                     milliseconds: remaining, roundsUp: true, ticking: running && remaining > 0,
                                     sideLabel: meal ? "Elapsed" : "Study", sideMilliseconds: phase == .idle ? nil : used)
        }
        return StudyTimerReading(subject: subject, status: status, label: meal ? "Time" : "Study",
                                 milliseconds: display.clockMs + advance, ticking: running)
    }
}

struct StudyTimerReading: Equatable, Sendable {
    var subject: String?
    var status: String
    var label = ""
    var milliseconds: Int64?
    var roundsUp = false
    var ticking = false
    var sideLabel = ""
    var sideMilliseconds: Int64?
    static let unavailable = Self(status: "Waiting for timer")

    var title: String {
        switch subject {
        case "408": "408"
        case "math": "Math"
        case "english": "English"
        case "politics": "Politics"
        case "meal": "Meal"
        case nil: "Timer"
        default: "No subject"
        }
    }

    var tint: Color {
        switch subject {
        case "408": Color(red: 0.57, green: 0.73, blue: 0.91)
        case "math": Palette.aqua
        case "english": Color(red: 0.83, green: 0.73, blue: 1)
        case "politics": Color(red: 0.87, green: 0.69, blue: 0.50)
        default: Palette.secondary
        }
    }

    static func clock(_ ms: Int64, roundsUp: Bool = false) -> String {
        let seconds = (max(0, ms) + (roundsUp ? 999 : 0)) / 1_000
        return String(format: "%02lld:%02lld:%02lld", seconds / 3_600, seconds / 60 % 60, seconds % 60)
    }

    var clock: String { milliseconds.map { Self.clock($0, roundsUp: roundsUp) } ?? "—" }

    var elapsedFraction: Double? {
        guard roundsUp, let elapsed = sideMilliseconds, let remaining = milliseconds,
              elapsed >= 0, remaining >= 0 else { return nil }
        let total = Double(elapsed) + Double(remaining)
        return total > 0 ? Double(elapsed) / total : nil
    }

    // Wake at the original clock's next whole second; rendering work never accumulates as time.
    var nextRefreshMs: Int64 {
        guard ticking, let milliseconds else { return 1_000 }
        let fraction = milliseconds % 1_000
        let delay = roundsUp && fraction != 0 ? fraction : 1_000 - fraction
        return max(16, delay)
    }
}

private actor StudyTimerFile {
    private let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/learning-guardian/state/timer.json")
    private var lastChange: Date?
    private var lastFileNumber: UInt64?
    private var cached: StudyTimerSnapshot?

    func latest() -> StudyTimerSnapshot? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let changed = attributes[.modificationDate] as? Date
            let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            if changed != lastChange || number != lastFileNumber || cached == nil {
                cached = try StudyTimerSnapshot.decode(Data(contentsOf: url))
                lastChange = changed
                lastFileNumber = number
            }
            return cached
        } catch {
            cached = nil
            return nil
        }
    }
}

struct StudyTimerStrip: View {
    let scale: CGFloat
    @State private var reading = StudyTimerReading.unavailable

    var body: some View {
        HStack(spacing: 9 * scale) {
            PanelSymbol(name: "timer", color: reading.tint, scale: scale)
                .overlay {
                    if let progress = reading.elapsedFraction {
                        Circle().stroke(reading.tint.opacity(0.17), lineWidth: 1.65 * scale)
                        Circle().trim(from: 0, to: progress)
                            .stroke(reading.tint, style: StrokeStyle(lineWidth: 1.65 * scale, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
            VStack(alignment: .leading, spacing: 1.5 * scale) {
                Text(reading.title).font(.system(size: 13.5 * scale, weight: .semibold))
                    .foregroundStyle(Palette.primary)
                Text(reading.status).font(.system(size: 10.5 * scale))
                    .foregroundStyle(Palette.secondary)
            }
            Spacer(minLength: 2 * scale)
            if let side = reading.sideMilliseconds {
                metric(reading.sideLabel, StudyTimerReading.clock(side), size: 14, primary: false)
                    .padding(.trailing, 8 * scale)
            }
            metric(reading.label, reading.clock, size: 18, primary: true)
        }
        .padding(.horizontal, 19 * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .lineLimit(1)
        .minimumScaleFactor(0.78)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("studyTimerStrip")
        .task {
            let file = StudyTimerFile()
            while !Task.isCancelled {
                let snapshot = await file.latest()
                guard !Task.isCancelled else { return }
                let current = snapshot?.reading(at: .now) ?? .unavailable
                if reading != current { reading = current }
                try? await Task.sleep(for: .milliseconds(current.nextRefreshMs))
            }
        }
    }

    private func metric(_ label: String, _ value: String, size: CGFloat, primary: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 1.5 * scale) {
            if !label.isEmpty {
                Text(label).font(.system(size: 10 * scale, weight: .medium))
                    .foregroundStyle(Palette.secondary)
            }
            Text(verbatim: value)
                .font(.system(size: size * scale, weight: .medium, design: .rounded))
                .monospacedDigit().foregroundStyle(primary ? Palette.primary : Palette.secondary)
        }
    }
}

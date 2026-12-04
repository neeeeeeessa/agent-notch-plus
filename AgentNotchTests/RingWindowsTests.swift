import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentNotch

/// The ring shows the main pool's session limit outside and its weekly limit inside.
/// The percentage is whichever of the two is closer to running out.
struct RingWindowsTests {
    private func window(_ id: String, _ used: Double, _ span: LimitWindow.Span?, pool: String? = nil, resets: Date? = nil) -> LimitWindow {
        LimitWindow(id: id, label: id, usedFraction: used, resetsAt: resets, span: span, pool: pool)
    }

    private func snapshot(_ windows: [LimitWindow], id: ProviderID = .antigravity) -> ProviderSnapshot {
        ProviderSnapshot(id: id, account: nil, plan: nil, windows: windows, fetchedAt: Date())
    }

    private var antigravity: [LimitWindow] {
        [window("gemini-session", 0, .session), window("gemini-weekly", 1, .weekly),
         window("3p-session", 0.2, .session, pool: "3p"), window("3p-weekly", 0.5, .weekly, pool: "3p")]
    }

    /// The screenshot case: Gemini weekly is spent while its session reads 0%.
    @Test func spentWeeklyDrivesThePercentage() {
        let ring = snapshot(antigravity)
        #expect(ring.ring.session?.id == "gemini-session")
        #expect(ring.ring.weekly?.id == "gemini-weekly")
        #expect(ring.headline?.usedFraction == 1)
    }

    /// The percentage never reads below either ring.
    @Test func percentageIsTheTighterLimit() {
        for session in stride(from: 0.0, through: 1.0, by: 0.25) {
            for weekly in stride(from: 0.0, through: 1.0, by: 0.25) {
                let ring = snapshot([window("s", session, .session), window("w", weekly, .weekly)], id: .codex)
                #expect(ring.headline?.usedFraction == max(session, weekly))
            }
        }
    }

    /// Another pool never reaches the ring, however full it is.
    @Test func otherPoolsStayOffTheRing() {
        let claude = snapshot([window("session", 0.2, .session), window("weekly", 0.3, .weekly),
                               window("weekly_opus", 1, .weekly, pool: "opus")], id: .claude)
        #expect(claude.ring.weekly?.id == "weekly")
        #expect(claude.headline?.usedFraction == 0.3)
    }

    /// With the main pool missing, the first window's pool is the one drawn, never a mix of two.
    @Test func ringNeverMixesPools() {
        let onlyThirdParty = snapshot(Array(antigravity.dropFirst(2)))
        #expect(onlyThirdParty.ring.session?.pool == "3p")
        #expect(onlyThirdParty.ring.weekly?.pool == "3p")
        let geminiWeeklyOnly = snapshot([window("gemini-weekly", 0.4, .weekly)] + antigravity.dropFirst(2))
        #expect(geminiWeeklyOnly.ring.session == nil)
        #expect(geminiWeeklyOnly.ring.weekly?.id == "gemini-weekly")
    }

    /// Saved readings from before spans, and Grok's single allowance, keep one outer ring.
    @Test func withoutSpansTheFirstWindowDrawsOutside() {
        let old = snapshot([window("a", 0.4, nil), window("b", 0.9, nil)])
        #expect(old.ring.session?.id == "a")
        #expect(old.ring.weekly == nil)
        #expect(old.headline?.id == "a")
        #expect(snapshot([]).headline == nil)
    }

    /// A stale reading is outdated once either drawn limit has reset.
    @Test func eitherResetOutdatesStaleReading() {
        let now = Date()
        var ring = snapshot([window("s", 0.5, .session, resets: now.addingTimeInterval(3600)),
                             window("w", 0.5, .weekly, resets: now.addingTimeInterval(-60))])
        ring.fetchedAt = now.addingTimeInterval(-60)
        #expect(ProviderStatus.ready(ring, stale: true).isOutdated(at: now))
        #expect(!ProviderStatus.ready(ring, stale: false).isOutdated(at: now))
    }

    @Test func providersTagTheirWindows() throws {
        let json = #"{"five_hour":{"utilization":10},"seven_day":{"utilization":40},"limits":[{"kind":"weekly_scoped","scope":{"model":{"display_name":"Opus"}},"percent":70}]}"#
        let root = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let claude = ClaudeOAuthProvider().windows(from: root)
        #expect(claude.map(\.span) == [.session, .weekly, .weekly])
        #expect(claude.map(\.pool) == [nil, nil, "opus"])
        let codex = try CodexLocalProvider().snapshot(from: [
            "primary": ["used_percent": 20, "window_minutes": 300],
            "secondary": ["used_percent": 60, "window_minutes": 10080],
        ])
        #expect(codex.windows.map(\.span) == [.session, .weekly])
        #expect(codex.headline?.usedFraction == 0.6)
    }
}

/// Renders sample rings for review when AGENTNOTCH_RENDER_DIR is set. No account is read.
@MainActor
struct RingRenderTests {
    @Test func renderRings() throws {
        guard let dir = ProcessInfo.processInfo.environment["AGENTNOTCH_RENDER_DIR"] else { return }
        func w(_ id: String, _ used: Double, _ span: LimitWindow.Span?) -> LimitWindow {
            LimitWindow(id: id, label: id, usedFraction: used, resetsAt: nil, span: span)
        }
        func cell(_ id: ProviderID, _ windows: [LimitWindow]) -> some View {
            ProviderCell(id: id, status: .ready(ProviderSnapshot(id: id, account: nil, plan: nil, windows: windows, fetchedAt: Date()), stale: false), spinTurns: 0)
        }
        let row = HStack(spacing: 28) {
            cell(.antigravity, [w("gs", 0.02, .session), w("gemini-weekly", 1, .weekly)])
            cell(.antigravity, [w("gs", 0.6, .session), w("gemini-weekly", 0.34, .weekly)])
            cell(.claude, [w("session", 0.12, .session), w("weekly", 0.41, .weekly)])
            cell(.codex, [w("primary", 0.58, .session), w("secondary", 0.22, .weekly)])
            cell(.grokBuild, [w("credits", 0.55, nil)])
        }
        .padding(24)
        .background(.black)
        let renderer = ImageRenderer(content: row)
        renderer.scale = 4
        let image = try #require(renderer.cgImage)
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("rings.png"))
    }
}

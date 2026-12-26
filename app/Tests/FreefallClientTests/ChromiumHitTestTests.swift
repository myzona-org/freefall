import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Chromium browsers and Electron apps answer the accessibility hit test
/// from what they have and only start the real one, whose result comes with
/// the next call: a Background click into a page there asks again until the
/// answer settles. Fake hit tests only; no app is opened or read.
@Suite struct ChromiumHitTestTests {
    @Test func aPageIsAskedAgainUntilTheAnswerSettles() {
        var answers = ["AXScrollArea", "AXGroup", "AXLink", "AXLink", "AXLink"]
        var asked = 0, paused = 0
        let hit = Executor.settledHit(ask: { asked += 1; return answers.removeFirst() }, role: { $0 }, same: { $0 == $1 },
                                      retries: 5, pause: { paused += 1 })
        #expect(hit == "AXLink" && asked == 4 && paused == 3)
    }

    /// The guess and the real answer differ: the real one, asked once more,
    /// is what stands, never the guess.
    @Test func aStaleFirstAnswerIsNotTheOneUsed() {
        var answers = ["AXLink#old", "AXButton#new", "AXButton#new"]
        let hit = Executor.settledHit(ask: { answers.removeFirst() }, role: { String($0.prefix { $0 != "#" }) },
                                      same: { $0 == $1 }, retries: 3, pause: {})
        #expect(hit == "AXButton#new")
    }

    @Test func theTriesRunOutOnAPageThatNeverAnswers() {
        var asked = 0
        let hit = Executor.settledHit(ask: { asked += 1; return "AXScrollArea" }, role: { $0 }, same: { $0 == $1 },
                                      retries: 3, pause: {})
        #expect(hit == "AXScrollArea" && asked == 4)
    }

    @Test func aMissingAnswerKeepsTheLastOne() {
        var answers: [String?] = ["AXButton", nil, nil]
        let hit = Executor.settledHit(ask: { answers.removeFirst() }, role: { $0 }, same: { $0 == $1 }, retries: 2, pause: {})
        #expect(hit == "AXButton")
        #expect(Executor.settledHit(ask: { nil as String? }, role: { $0 }, same: { $0 == $1 }, retries: 2, pause: {}) == nil)
    }

    /// Through the click's own seam: a native app is asked once, a page until
    /// the same element answers twice.
    @Test func onlyAPageIsAskedTwice() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        var asked = 0, slept = 0
        ex.hitTest = { app, _ in asked += 1; return app }
        ex.hitSleep = { _ in slept += 1 }
        _ = ex.axClickAt(1, CGPoint(x: 5, y: 5), false, [])
        #expect(asked == 1 && slept == 0)
        asked = 0
        _ = ex.axClickAt(1, CGPoint(x: 5, y: 5), true, [])
        #expect(asked == 2 && slept == 1)  // the same (non-coarse) element twice: settled
    }

    @Test func thePageAndTheWindowAreNotASettledAnswer() {
        for role in ["AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXGroup"] {
            #expect(Executor.coarseHitRoles.contains(role))
        }
        for role in ["AXButton", "AXLink", "AXStaticText", "AXCell", "AXImage", "AXTextField"] {
            #expect(!Executor.coarseHitRoles.contains(role))
        }
    }

    @Test func theRetriesAreShort() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        #expect(ex.hitRetries <= 3 && ex.hitRetryDelay <= 0.15)
    }
}

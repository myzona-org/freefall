import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Chromium browsers and Electron apps answer the accessibility hit test
/// from a cache and only start the real one, and build a page's tree once
/// an assistive client reads the application's role: a Background click
/// there asks again until the answer settles. Fake hit tests only.
@Suite struct ChromiumHitTestTests {
    @Test func anAppThatAsksTwiceIsAskedAgainUntilTheAnswerSettles() {
        var answers = ["AXScrollArea", "AXGroup", "AXLink", "AXLink", "AXLink"]
        var asked = 0, paused = 0
        let hit = Executor.settledHit(ask: { asked += 1; return answers.removeFirst() }, role: { $0 }, same: { $0 == $1 },
                                      retries: 5, pause: { paused += 1 })
        #expect(hit == "AXLink" && asked == 4 && paused == 3)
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

    @Test func anOrdinaryAppIsAskedOnce() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        var asked = 0
        ex.hitTest = { app, _ in asked += 1; return app }
        ex.asksTwice = { _ in false }
        _ = ex.backgroundHit(AXNode.application(pid: 1), at: CGPoint(x: 5, y: 5), pid: 1)
        #expect(asked == 1)
        asked = 0
        var slept = 0
        ex.asksTwice = { _ in true }
        ex.hitSleep = { _ in slept += 1 }
        _ = ex.backgroundHit(AXNode.application(pid: 1), at: CGPoint(x: 5, y: 5), pid: 1)
        #expect(asked == 2 && slept == 1)  // the same (non-coarse) element twice: settled
    }

    @Test func chromiumBrowsersAndElectronAppsAskTwice() {
        #expect(SecureFieldMask.wantsManualAccessibility(bundleID: "com.google.Chrome", electron: false))
        #expect(SecureFieldMask.wantsManualAccessibility(bundleID: "com.brave.Browser", electron: false))
        #expect(SecureFieldMask.wantsManualAccessibility(bundleID: "com.microsoft.edgemac", electron: false))
        #expect(SecureFieldMask.wantsManualAccessibility(bundleID: "company.thebrowser.Browser", electron: false))
        #expect(SecureFieldMask.wantsManualAccessibility(bundleID: "com.example.chat", electron: true))
        #expect(!SecureFieldMask.wantsManualAccessibility(bundleID: "com.apple.Safari", electron: false))
    }

    @Test func thePageAndTheWindowAreNeverPressed() {
        for role in ["AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXSheet"] {
            #expect(Executor.neverPressed.contains(role))
        }
        for role in ["AXButton", "AXLink", "AXGroup", "AXStaticText", "AXCell", "AXImage"] {
            #expect(!Executor.neverPressed.contains(role))
        }
        #expect(Executor.coarseHitRoles.contains("AXWebArea") && !Executor.coarseHitRoles.contains("AXLink"))
    }
}

import ApplicationServices
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Background mode's fallback (events posted to the app's process) reports
/// a click, keys or text done only once the app or the screen shows an
/// effect; otherwise the brain gets `no_effect`. Only a recording poster
/// and fake observers: no app is opened and nothing is posted to the OS.
@Suite struct BackgroundEffectTests {
    /// A display far off any real screen: a click's global point lands on no
    /// real window, so the stub pid (not the app under the point) gets it.
    static let mapping = Mapping(shotW: 1000, shotH: 1000,
                                 display: DisplayGeometry(id: 1, x: -100_000, y: -100_000, widthPt: 1000, heightPt: 1000, scale: 1))

    /// A fake app: what the executor's observer reads, scripted per read.
    final class App {
        var readings: [AXSnapshot?]
        var reads = 0
        init(_ readings: [AXSnapshot?]) { self.readings = readings }
        func read() -> AXSnapshot? {
            defer { reads += 1 }
            return readings[min(reads, readings.count - 1)]
        }
    }

    func executor(_ app: App, screen: ((Double) -> Bool)? = nil) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster()
        let ex = Executor(mode: .background, poster: poster)
        ex.preferAX = false  // straight to the posted-events fallback
        ex.resolveOpen = { _ in .app(path: "/tmp/FixtureApp.app") }
        ex.performOpen = { _, _ in nil }
        ex.runningPID = { _ in 42 }
        ex.typesIntoSecureField = { false }  // not a password field (the stub pid cannot be read)
        _ = ex.execute(.open(target: "FixtureApp"), mapping: nil)  // keys and clicks go to the stub pid
        ex.observeApp = { _ in app.read() }
        ex.screenChangedAfter = screen
        ex.effectWait = 0.05
        ex.effectSleep = { _ in }
        return (ex, poster)
    }

    static let idle = AXSnapshot(focus: 1, focusRole: "AXWebArea", windowCount: 1)
    static let focusedField = AXSnapshot(focus: 2, focusRole: "AXTextField", focusValue: 0, windowCount: 1)

    // MARK: no effect: not done

    @Test func aClickTheAppIgnoresIsNotReportedDone() throws {
        let (ex, poster) = executor(App([Self.idle]))
        let out = ex.execute(.click(x: 500, y: 500, button: .left, count: 1), mapping: Self.mapping)
        #expect(!out.ok && out.via == "pid-events")
        #expect(out.error?.hasPrefix("no_effect: the app did not react to the posted click") == true)
        #expect(out.observed["effect"] == "none")
        // The events did go out: the brain is told the app ignored them, not that nothing was tried.
        #expect(poster.log.contains { $0.0.kind == .mouseDown } && poster.log.allSatisfy { $0.1 == .process(42) })
    }

    @Test func keysTheAppIgnoresAreNotReportedDone() {
        let (ex, _) = executor(App([Self.idle]))
        let out = ex.execute(.press(keys: ["cmd", "l"]), mapping: nil)
        #expect(!out.ok && out.error?.hasPrefix("no_effect: the app did not react to the posted keys") == true)
        let typed = ex.execute(.type(text: "example.com"), mapping: nil)
        #expect(!typed.ok && typed.error?.hasPrefix("no_effect: the app did not react to the posted text") == true)
    }

    // MARK: an effect: done, and named

    @Test func aFocusChangeAfterTheKeysCountsAsDone() {
        let app = App([Self.idle, Self.idle, Self.focusedField])
        let (ex, _) = executor(app)
        let out = ex.execute(.press(keys: ["cmd", "l"]), mapping: nil)
        #expect(out.ok && out.via == "pid-events" && out.observed["effect"] == "focus")
        #expect(app.reads >= 3)
    }

    @Test func aValueChangeAfterTypingCountsAsDone() {
        var after = Self.focusedField
        after.focusValue = "example.com".hashValue
        let (ex, _) = executor(App([Self.focusedField, after]))
        let out = ex.execute(.type(text: "example.com"), mapping: nil)
        #expect(out.ok && out.observed["effect"] == "value")
    }

    @Test func aScreenChangeAfterTheClickCountsAsDone() {
        var asked: [Double] = []
        let (ex, _) = executor(App([Self.idle]), screen: { t in asked.append(t); return asked.count >= 2 })
        let out = ex.execute(.click(x: 500, y: 500, button: .left, count: 1), mapping: Self.mapping)
        #expect(out.ok && out.observed["effect"] == "screen")
        #expect(asked.allSatisfy { $0 == out.postedAt })  // frames before the post never count
    }

    @Test func aFrameBeforeThePostDoesNotCount() {
        let log = ScreenChangeLog()
        log.note(changed: [0, 0, 10, 10], at: 1.0)
        #expect(log.changed(after: 1.0) == false && log.changed(after: 0.5) == true)
        log.note(changed: [], at: 2.0)  // a heartbeat: the same picture
        #expect(log.changed(after: 1.0) == false)
        log.note(changed: nil, at: 3.0)
        #expect(log.changed(after: 1.0) == false)
        log.note(changed: [1, 1, 2, 2], at: 2.5)
        #expect(log.changed(after: 1.0) == true && log.changed(after: 2.5) == false)
    }

    // MARK: nothing to observe: the old answer, without a wait

    @Test func withNoWitnessThePostIsUnverifiedNotFailed() {
        let (ex, _) = executor(App([nil]))
        var slept = 0
        ex.effectSleep = { _ in slept += 1 }
        let out = ex.execute(.press(keys: ["cmd", "l"]), mapping: nil)
        #expect(out.ok && out.via == "pid-events" && out.observed["effect"] == "unverified")
        #expect(slept == 0)
    }

    @Test func anAppThatStopsAnsweringMidWaitStillGetsTheScreenWitness() {
        let (ex, _) = executor(App([Self.idle, nil, nil]), screen: { _ in true })
        let out = ex.execute(.press(keys: ["return"]), mapping: nil)
        #expect(out.ok && out.observed["effect"] == "screen")
    }

    // MARK: what is checked

    @Test func onlyClicksKeysAndTextMustShowAnEffect() throws {
        var held = HeldState()
        func planned(_ c: Command) throws -> [OSEvent] { try EventPlanner.plan(c, mapping: Self.mapping, held: &held) }
        #expect(try Executor.expectsEffect(.click(x: 1, y: 1, button: .left, count: 1), planned: planned(.click(x: 1, y: 1, button: .left, count: 1))))
        #expect(try Executor.expectsEffect(.double(x: 1, y: 1), planned: planned(.double(x: 1, y: 1))))
        #expect(try Executor.expectsEffect(.press(keys: ["return"]), planned: planned(.press(keys: ["return"]))))
        #expect(try Executor.expectsEffect(.press(keys: ["cmd", "l"]), planned: planned(.press(keys: ["cmd", "l"]))))
        #expect(try Executor.expectsEffect(.type(text: "hi"), planned: planned(.type(text: "hi"))))
        // A modifier alone, a copy chord, a scroll or a move change nothing an observer can see.
        #expect(try !Executor.expectsEffect(.press(keys: ["shift"]), planned: planned(.press(keys: ["shift"]))))
        #expect(try !Executor.expectsEffect(.press(keys: ["cmd", "c"]), planned: planned(.press(keys: ["cmd", "c"]))))
        #expect(try !Executor.expectsEffect(.scroll(x: 1, y: 1, dx: 0, dy: 3), planned: planned(.scroll(x: 1, y: 1, dx: 0, dy: 3))))
        #expect(try !Executor.expectsEffect(.move(x: 1, y: 1), planned: planned(.move(x: 1, y: 1))))
        #expect(!Executor.expectsEffect(.click(x: 1, y: 1, button: .left, count: 1), planned: []))
    }

    @Test func aCopyChordIsDoneWithoutAnEffect() {
        let (ex, poster) = executor(App([Self.idle]))
        let out = ex.execute(.press(keys: ["cmd", "c"]), mapping: nil)
        #expect(out.ok && out.via == "pid-events" && out.observed["effect"] == nil)
        #expect(poster.log.contains { $0.0.kind == .keyDown })
    }

    @Test func theSnapshotNamesTheFirstThingThatChanged() {
        let a = AXSnapshot(focus: 1, focusRole: "AXTextField", focusValue: 1, focusTitle: "Address", selection: "0,0",
                           window: 9, windowTitle: "New Tab", windowCount: 1)
        #expect(AXSnapshot.change(from: a, to: a) == nil)
        var b = a
        b.focus = 2
        #expect(AXSnapshot.change(from: a, to: b) == "focus")
        b = a
        b.focusValue = 2
        #expect(AXSnapshot.change(from: a, to: b) == "value")
        b = a
        b.selection = "0,7"
        #expect(AXSnapshot.change(from: a, to: b) == "selection")
        b = a
        b.windowTitle = "Example Domain"
        #expect(AXSnapshot.change(from: a, to: b) == "title")
        b = a
        b.windowCount = 2
        #expect(AXSnapshot.change(from: a, to: b) == "window")
    }

    @Test func theErrorNamesWhatWasPostedAndHowLongItWaited() {
        let text = Executor.noEffect(.press(keys: ["return"]), waited: 0.8)
        #expect(text.hasPrefix("no_effect: the app did not react to the posted keys within 800 ms"))
        #expect(Executor.noEffect(.type(text: "x"), waited: 0.8).contains("posted text"))
        #expect(Executor.noEffect(.click(x: 1, y: 1, button: .left, count: 1), waited: 0.8).contains("posted click"))
    }
}

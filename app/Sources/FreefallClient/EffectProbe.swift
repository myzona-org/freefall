import ApplicationServices
import Foundation
import FreefallCore

/// What a posted event can change in the target app, read through
/// Accessibility before and after a Background post to its process
/// (`Executor.background`, the pid-events fallback). Any difference between
/// two readings is an effect; none inside the wait, and the frame unchanged
/// too, means the app ignored the events (a background app can: Chromium
/// browsers and System Settings did, public #1297, #928).
///
/// Only identities, hashes, roles and titles are kept: never the text of a
/// field, and nothing at all of a secure field's value.
public struct AXSnapshot: Equatable, Sendable {
    /// The focused element (CFHash identity), its role, a hash of its value
    /// and its title; nil when there is none or a read failed.
    public var focus: Int?
    public var focusRole: String?
    public var focusValue: Int?
    public var focusTitle: String?
    /// The focused element's selected text range, "location,length".
    public var selection: String?
    /// The focused window (identity) and its title; how many windows the app has.
    public var window: Int?
    public var windowTitle: String?
    public var windowCount: Int?

    public init(focus: Int? = nil, focusRole: String? = nil, focusValue: Int? = nil, focusTitle: String? = nil,
                selection: String? = nil, window: Int? = nil, windowTitle: String? = nil, windowCount: Int? = nil)
    {
        self.focus = focus
        self.focusRole = focusRole
        self.focusValue = focusValue
        self.focusTitle = focusTitle
        self.selection = selection
        self.window = window
        self.windowTitle = windowTitle
        self.windowCount = windowCount
    }

    /// The first thing that differs, named for `observed.effect`
    /// ("focus", "value", "selection", "title", "window"), or nil when
    /// nothing did.
    public static func change(from before: AXSnapshot, to after: AXSnapshot) -> String? {
        if before.focus != after.focus || before.focusRole != after.focusRole { return "focus" }
        if before.focusValue != after.focusValue { return "value" }
        if before.selection != after.selection { return "selection" }
        if before.focusTitle != after.focusTitle || before.windowTitle != after.windowTitle { return "title" }
        if before.window != after.window || before.windowCount != after.windowCount { return "window" }
        return nil
    }

    /// How long one Accessibility read of the app may take: a hung app must
    /// not stall the command (the default is 6 s per call).
    static let messagingTimeout: Float = 0.25

    /// The app's state now, or nil when it cannot be read at all (no
    /// Accessibility permission, no such process, an app that does not
    /// answer): then nothing it does can be seen this way.
    public static func read(pid: pid_t) -> AXSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard err == .success || err == .noValue || err == .attributeUnsupported else { return nil }
        var out = AXSnapshot()
        out.windowCount = (raw as? [AXUIElement])?.count ?? 0
        let node = AXNode(app)
        if let f = node.focused {
            AXUIElementSetMessagingTimeout(f.element, messagingTimeout)
            out.focus = Int(truncatingIfNeeded: CFHash(f.element))
            out.focusRole = f.role
            out.focusTitle = f.title.isEmpty ? nil : f.title
            if !f.isSecure {
                out.focusValue = f.value?.hashValue
                if let r = f.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(r) == AXValueGetTypeID() {
                    var range = CFRange()
                    if AXValueGetValue(r as! AXValue, .cfRange, &range) { out.selection = "\(range.location),\(range.length)" }
                }
            }
        }
        if let w = node.node(kAXFocusedWindowAttribute) ?? node.node(kAXMainWindowAttribute) {
            out.window = Int(truncatingIfNeeded: CFHash(w.element))
            out.windowTitle = w.title.isEmpty ? nil : w.title
        }
        return out
    }
}

/// The last time a captured frame showed a change (session clock), written
/// from the capture callback and read from the executor's queue: the second
/// witness, besides Accessibility, that a Background post did something.
public final class ScreenChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastChangeAt: Double?

    public init() {}

    /// A frame came: `changed` is the capturer's changed rect ([] = a
    /// heartbeat, the same picture), `at` its session-clock time.
    public func note(changed: [Int]?, at: Double) {
        guard let changed, !changed.isEmpty else { return }
        lock.lock()
        lastChangeAt = max(lastChangeAt ?? at, at)
        lock.unlock()
    }

    /// A frame captured after `t` showed a change.
    public func changed(after t: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastChangeAt.map { $0 > t } ?? false
    }
}

extension Executor {
    /// Which Background fallback posts must show an effect to count as done:
    /// a click, keys and typed text. Not a modifier alone (`press shift`),
    /// not a copy chord (nothing visible changes when it works), and not
    /// moves, scrolls, drags, holds or releases.
    static func expectsEffect(_ cmd: Command, planned: [OSEvent]) -> Bool {
        guard !planned.isEmpty else { return false }
        switch cmd {
        case .click, .double:
            return true
        case .type(let text):
            return !text.isEmpty
        case .press(let keys):
            let chord = chordKeys(keys)
            if chord.isSubset(of: ["cmd", "control", "option", "shift"]) { return false }
            return !silentChords.contains(chord)
        default:
            return false
        }
    }

    /// Chords that change nothing an observer can see when they work.
    static let silentChords: [Set<String>] = [["cmd", "c"], ["cmd", "shift", "c"], ["cmd", "option", "c"]]

    /// What a command posted events for, for the error text.
    static func postedWhat(_ cmd: Command) -> String {
        switch cmd {
        case .click, .double: return "click"
        case .type: return "text"
        default: return "keys"
        }
    }

    static func noEffect(_ cmd: Command, waited: Double) -> String {
        "no_effect: the app did not react to the posted \(postedWhat(cmd)) within \(Int((waited * 1000).rounded())) ms "
            + "(its focus, text, selection and windows did not change, nor did the screen); events posted to an "
            + "app's process are ignored by some apps"
    }

    /// After a Background post to `pid`: the first effect seen inside
    /// `effectWait` (an Accessibility change from `before`, or a frame that
    /// changed after `since`), or nil when none came. With neither witness
    /// (`before` nil and no capture), "unverified": nothing can be seen, so
    /// nothing is waited for.
    func waitForEffect(pid: pid_t, before: AXSnapshot?, since: Double) -> String? {
        let frames = screenChangedAfter
        guard before != nil || frames != nil else { return "unverified" }
        let deadline = Date().addingTimeInterval(effectWait)
        while true {
            if let before, let after = observeApp(pid), let what = AXSnapshot.change(from: before, to: after) { return what }
            if let frames, frames(since) { return "screen" }
            if !(Date() < deadline) { return nil }
            effectSleep(effectPollUs)
        }
    }
}

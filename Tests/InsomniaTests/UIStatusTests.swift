import AppKit
import XCTest
@testable import Insomnia

final class UIStatusTests: XCTestCase {
    @MainActor
    func testStatusHostUsesIntrinsicSizingAndHasAnIdleFittingSize() {
        let harness = Harness()
        defer { harness.home.destroy() }
        let root = StatusRootView(model: MenuBarModel(), manager: harness.makeManager(), onTap: {}, onWidthChange: { _ in })

        let host = StatusItemController.makeHostingView(root)

        XCTAssertTrue(host.sizingOptions.contains(.intrinsicContentSize))
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    /// The countdown a start will read is projected from the same session
    /// arithmetic the manager uses, in the shape that session will keep.
    @MainActor
    func testProjectedStartCountdownMatchesTheSessionShape() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let month: TimeInterval = 30 * 24 * 3600
        XCTAssertEqual(MenuBarModel.projectedStartCountdown(now: now, duration: 90 * 60, maxDuration: month), "1:30:00")
        let twoDays = MenuBarModel.projectedStartCountdown(now: now, duration: 2 * 86400, maxDuration: month)
        XCTAssertEqual(twoDays, SessionMath.formatCountdown(remaining: 2 * 86400, shape: .days))
        XCTAssertTrue(twoDays.hasPrefix("2d "))
        // The projection ticks: eight seconds into the wait it reads eight
        // seconds less, in the shape it was projected in.
        let projection = MenuBarModel.projectedStart(now: now, duration: 90 * 60, maxDuration: month)
        XCTAssertEqual(projection.shape, .hours)
        XCTAssertEqual(projection.endsAt, now.addingTimeInterval(90 * 60))
        XCTAssertEqual(projection.countdown(at: now), "1:30:00")
        XCTAssertEqual(projection.countdown(at: now.addingTimeInterval(8)), "1:29:52")
        XCTAssertEqual(projection.countdown(at: now.addingTimeInterval(2 * 3600)), "0:00:00")
        // A short start reads in the minutes shape, and the clamp applies.
        XCTAssertEqual(MenuBarModel.projectedStartCountdown(now: now, duration: 30 * 60, maxDuration: month), "30:00")
        XCTAssertEqual(MenuBarModel.projectedStartCountdown(now: now, duration: 5 * 3600, maxDuration: 3600), "1:00:00")
    }

    @MainActor
    func testTickAnimationIsShorterThanBaseAndHoldIsSubSecond() {
        XCTAssertEqual(Motion.holdDuration, 0.6, accuracy: 0.0001)
        XCTAssertLessThan(Motion.holdDuration, 1)
        XCTAssertEqual(Motion.tick(reduceMotion: true), Motion.reduced)
        XCTAssertNotEqual(Motion.tick(reduceMotion: false), Motion.base)
    }

    /// The blink was over in a handful of frames and barely read. It has to
    /// be slower than the baseline spring so the lid lift and the lash
    /// hand-over are seen, and slower than the Reduce Motion crossfade too.
    @MainActor
    func testTheBlinkIsSlowerThanTheBaseSpring() {
        XCTAssertGreaterThan(Motion.blinkResponse, Motion.baseResponse)
        XCTAssertEqual(Motion.blink(opening: true, reduceMotion: false), .spring(response: 0.95, dampingFraction: 0.9))
        XCTAssertEqual(Motion.blink(opening: false, reduceMotion: false), .spring(response: 0.8, dampingFraction: 0.95))
        XCTAssertEqual(Motion.blink(opening: true, reduceMotion: false), Motion.blink)
        XCTAssertNotEqual(Motion.blink, Motion.base)
        XCTAssertEqual(Motion.blink(opening: true, reduceMotion: true), .easeInOut(duration: 0.3))
        XCTAssertEqual(Motion.blink(opening: false, reduceMotion: true), .easeInOut(duration: 0.3))
        XCTAssertGreaterThan(Motion.reducedBlinkDuration, 0.15)
    }

    /// The extension projection is created at Enter over a live session;
    /// it has to show at once, not wait for the manager to confirm it.
    @MainActor
    func testAPendingProjectionShowsOverTheLiveCountdown() {
        XCTAssertEqual(StatusRootView.countdownText(pending: "2:00:00", live: "1:00:00", phase: .running), "2:00:00")
        XCTAssertEqual(StatusRootView.countdownText(pending: "2:00:00", live: "", phase: .starting), "2:00:00")
        XCTAssertEqual(StatusRootView.countdownText(pending: nil, live: "1:00:00", phase: .running), "1:00:00")
        XCTAssertEqual(StatusRootView.countdownText(pending: nil, live: "", phase: .starting), MenuBarModel.startingText)
        XCTAssertEqual(StatusRootView.countdownText(pending: nil, live: "", phase: .idle), "")
    }

    func testCountdownShapeIsDerivedFromSessionSpan() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Session(startedAt: t0, endsAt: t0.addingTimeInterval(30 * 60)).countdownShape, .minutes)
        XCTAssertEqual(Session(startedAt: t0, endsAt: t0.addingTimeInterval(3600)).countdownShape, .hours)
        XCTAssertEqual(Session(startedAt: t0, endsAt: t0.addingTimeInterval(4 * 3600)).countdownShape, .hours)
        XCTAssertEqual(Session(startedAt: t0, endsAt: t0.addingTimeInterval(2 * 86400)).countdownShape, .days)
        // The shape rides on the persisted span, so it comes back identical after a reload.
        let s = Session(startedAt: t0, endsAt: t0.addingTimeInterval(4 * 3600))
        let data = try! JSONEncoder().encode(s)
        XCTAssertEqual(try! JSONDecoder().decode(Session.self, from: data).countdownShape, .hours)
    }

    @MainActor
    func testCountdownTextTicksInHoursShapeAndPausesWithLid() async {
        let h = Harness()
        defer { h.home.destroy() }
        let m = h.makeManager()
        await m.start(duration: 4 * 3600)
        XCTAssertEqual(m.countdownText, "4:00:00")
        XCTAssertEqual(m.remainingText, "4h")

        h.clock.advance(3 * 3600 + 55 * 60 + 53)
        m.refreshCountdown()
        XCTAssertEqual(m.countdownText, "0:04:07")
        XCTAssertEqual(m.remainingText, "4m")

        m.pauseCountdown()
        h.clock.advance(60)
        XCTAssertEqual(m.countdownText, "0:04:07")
        m.resumeCountdown()
        XCTAssertEqual(m.countdownText, "0:03:07")

        await m.end(reason: .user)
        XCTAssertEqual(m.countdownText, "")
    }

    @MainActor
    func testCountdownTextUsesMinutesShapeForShortSession() async {
        let h = Harness()
        defer { h.home.destroy() }
        let m = h.makeManager()
        await m.start(duration: 30 * 60)
        XCTAssertEqual(m.countdownText, "30:00")
        h.clock.advance(29 * 60 + 51)
        m.refreshCountdown()
        XCTAssertEqual(m.countdownText, "00:09")
    }

    func testSleepHeldLine() {
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: true, sleepHeld: true),
            SleepHeldLine.Line(text: "Sleep held per journal \u{2014} not verified live", isWarning: false)
        )
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: true, sleepHeld: false),
            SleepHeldLine.Line(text: "Sleep is not held \u{2014} this session is not keeping the Mac awake", isWarning: true)
        )
        XCTAssertEqual(
            SleepHeldLine.line(sessionActive: false, sleepHeld: true),
            SleepHeldLine.Line(text: "Sleep still held with no session", isWarning: true)
        )
        XCTAssertNil(SleepHeldLine.line(sessionActive: false, sleepHeld: false))
    }

    @MainActor
    func testPlaceholderReportsNothing() {
        let s = PlaceholderStatus()
        XCTAssertFalse(s.lidClosed)
        XCTAssertNil(s.batteryPercent)
        XCTAssertFalse(s.isCharging)
        XCTAssertNil(s.wifiSSID)
        XCTAssertNil(s.lastGap)
        XCTAssertEqual(s.frozenCount, 0)
        XCTAssertFalse(s.dockerPaused)
        XCTAssertTrue(s.throttledBrowsers.isEmpty)
        XCTAssertEqual(s.hotspotPasswordReports, [])
        XCTAssertNil(s.instantWatts())
        s.refreshInstant()
        s.refreshOnDemand()
        s.relaunchUnthrottled(ThrottledBrowser(bundleId: "com.google.Chrome", name: "Chrome"))
    }

    func testMachineLine() {
        XCTAssertEqual(
            StatusLines.machine(lidClosed: true, watts: 4.12, wifiSSID: "iPhone", batteryPercent: nil, isCharging: false),
            "Lid: closed \u{00B7} 4.1 W \u{00B7} Wi-Fi: iPhone"
        )
        XCTAssertEqual(
            StatusLines.machine(lidClosed: false, watts: nil, wifiSSID: nil, batteryPercent: nil, isCharging: false),
            "Lid: open"
        )
        XCTAssertEqual(
            StatusLines.machine(lidClosed: false, watts: nil, wifiSSID: "", batteryPercent: 82, isCharging: true),
            "Lid: open \u{00B7} 82% charging"
        )
    }

    func testActionsLine() {
        XCTAssertNil(StatusLines.actions(frozenCount: 0, dockerPaused: false, lastGap: nil))
        XCTAssertEqual(StatusLines.actions(frozenCount: 3, dockerPaused: true, lastGap: nil), "3 apps frozen \u{00B7} Docker paused")
        XCTAssertEqual(StatusLines.actions(frozenCount: 1, dockerPaused: false, lastGap: 12.4), "1 app frozen \u{00B7} last gap 12s")
        XCTAssertEqual(StatusLines.actions(frozenCount: 0, dockerPaused: true, lastGap: 0), "Docker paused")
    }

    func testThrottleWarning() {
        XCTAssertNil(StatusLines.throttleWarning([]))
        XCTAssertEqual(StatusLines.throttleWarning(["Chrome"]), "\u{26A0} Chrome is throttled")
        XCTAssertEqual(StatusLines.throttleWarning(["Chrome", "Arc"]), "\u{26A0} Chrome and Arc are throttled")
        XCTAssertEqual(StatusLines.throttleWarning(["Chrome", "Arc", "Chromium"]), "\u{26A0} Chrome, Arc, and Chromium are throttled")
    }

    func testMenuListsStatusThenSettingsAndQuit() {
        let items = StatusMenu.items(
            sessionActive: true,
            sleepHeld: true,
            machine: "Lid: closed \u{00B7} 82%",
            actions: "3 apps frozen",
            throttledBrowsers: [Self.chrome],
            error: nil
        )
        XCTAssertEqual(items, [
            StatusMenu.Item(title: "Sleep held per journal \u{2014} not verified live", kind: .info),
            StatusMenu.Item(title: "Lid: closed \u{00B7} 82%", kind: .info),
            StatusMenu.Item(title: "3 apps frozen", kind: .info),
            StatusMenu.Item(title: "\u{26A0} Chrome is throttled", kind: .warning),
            StatusMenu.Item(title: "Relaunch Chrome unthrottled", kind: .relaunchBrowser(Self.chrome)),
            StatusMenu.Item(title: "", kind: .separator),
            StatusMenu.Item(title: StatusMenu.settingsTitle, kind: .settings),
            StatusMenu.Item(title: StatusMenu.quitTitle, kind: .quit),
        ])
    }

    func testIdleMenuIsJustSettingsAndQuitWithNoLeadingSeparator() {
        let items = StatusMenu.items(
            sessionActive: false,
            sleepHeld: false,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: ""
        )
        XCTAssertEqual(items, [
            StatusMenu.Item(title: StatusMenu.settingsTitle, kind: .settings),
            StatusMenu.Item(title: StatusMenu.quitTitle, kind: .quit),
        ])
        XCTAssertFalse(items.contains { $0.kind == .separator })
    }

    func testMenuShowsTheLastErrorAsAWarning() {
        let items = StatusMenu.items(
            sessionActive: false,
            sleepHeld: false,
            machine: nil,
            actions: nil,
            throttledBrowsers: [],
            error: "sudo: a password is required"
        )
        XCTAssertEqual(items.first, StatusMenu.Item(title: "\u{26A0} sudo: a password is required", kind: .warning))
        XCTAssertEqual(items.map(\.kind), [.warning, .separator, .settings, .quit])
    }

    /// A hotspot join skipped for want of a password is a warning line in
    /// the menu, between the browser items and the session error, so the
    /// failure is never silent.
    func testMenuShowsTheHotspotPasswordProblemAsAWarning() {
        let items = StatusMenu.items(
            sessionActive: true,
            sleepHeld: true,
            machine: nil,
            actions: nil,
            throttledBrowsers: [Self.chrome],
            hotspotWarnings: [HotspotPasswordProblem.unreadable.menuLine(for: "Phone")],
            error: "sudo: a password is required"
        )
        XCTAssertEqual(
            items.map(\.kind),
            [.info, .warning, .relaunchBrowser(Self.chrome), .warning, .warning, .separator, .settings, .quit]
        )
        XCTAssertEqual(items[3], StatusMenu.Item(
            title: "\u{26A0} Password for \u{201C}Phone\u{201D} unreadable by this build: enter it again in Settings",
            kind: .warning
        ))
        XCTAssertEqual(
            StatusMenu.items(sessionActive: false, sleepHeld: false, machine: nil, actions: nil, throttledBrowsers: [], hotspotWarnings: [" "], error: nil).map(\.kind),
            [.settings, .quit]
        )
    }

    /// Each problem has a menu line and a sentence for the notification,
    /// both naming the network, and a status for its row in Settings.
    func testHotspotPasswordProblemCopy() {
        XCTAssertEqual(HotspotPasswordProblem.missing.menuLine(for: "Phone"), "\u{26A0} No password saved for \u{201C}Phone\u{201D}: enter it in Settings")
        XCTAssertEqual(HotspotPasswordProblem.missing.explanation(for: "Phone"), "No password is saved for \u{201C}Phone\u{201D}. Enter it in Settings.")
        XCTAssertEqual(HotspotPasswordProblem.missing.settingsStatus, "No password saved")
        XCTAssertTrue(HotspotPasswordProblem.unreadable.settingsStatus.contains("Set it again"))
        XCTAssertTrue(HotspotPasswordProblem.unreadable.explanation(for: "Phone").hasSuffix("Enter it again in Settings."))
        XCTAssertEqual(HotspotPasswordProblem.error("keychain: boom").menuLine(for: "Phone"), "\u{26A0} Password for \u{201C}Phone\u{201D} unreadable: keychain: boom")
        XCTAssertEqual(HotspotPasswordProblem.error("keychain: boom").settingsStatus, "The saved password can't be read: keychain: boom")
        XCTAssertEqual(KeychainError(status: errSecAuthFailed).problem, .unreadable)
        XCTAssertEqual(KeychainError(status: errSecInteractionNotAllowed).problem, .unreadable)
        XCTAssertEqual(KeychainError(status: errSecInvalidOwnerEdit).problem, .unreadable)
        XCTAssertEqual(KeychainError(status: errSecParam).problem, .error("keychain: One or more parameters passed to a function were not valid."))
    }

    /// The relaunch item asks first, since the browser is quit and its
    /// windows come back only through its own session restore. Cancel
    /// hands nothing on; confirming hands on the bundle id and name the
    /// item carried, even when a scan emptied the list during the alert.
    @MainActor
    func testRelaunchAsksBeforeQuittingAndCancelDoesNothing() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let source = RecordingStatusSource()
        source.throttledBrowsers = [Self.chrome, Self.arc]
        let asked = Locked<[String]>([])
        let answer = Locked(false)
        let controller = StatusItemController(
            manager: h.makeManager(),
            status: source,
            showSettings: {},
            confirmRelaunch: { name in
                asked.value.append(name)
                source.throttledBrowsers = []
                return answer.value
            }
        )

        controller.relaunchBrowser(Self.chrome)
        XCTAssertEqual(asked.value, ["Chrome"])
        XCTAssertEqual(source.relaunched, [])

        answer.value = true
        controller.relaunchBrowser(Self.arc)
        XCTAssertEqual(asked.value, ["Chrome", "Arc"])
        XCTAssertEqual(source.relaunched, [Self.arc])
    }

    private static let chrome = ThrottledBrowser(bundleId: "com.google.Chrome", name: "Chrome")
    private static let arc = ThrottledBrowser(bundleId: "company.thebrowser.Browser", name: "Arc")

    /// The prompt names the browser, says the windows depend on the
    /// browser's own startup setting, and gives the 10 s rule.
    func testRelaunchPromptCopy() {
        let prompt = RelaunchPrompt(browser: "Chrome")
        XCTAssertEqual(prompt.title, "Quit and relaunch Chrome?")
        XCTAssertEqual(
            prompt.message,
            "Insomnia quits Chrome and opens it again with the two flags that stop it throttling hidden windows. Your windows and tabs come back only if Chrome is set to reopen them on startup. If Chrome has not quit after 10 s, nothing is relaunched."
        )
        XCTAssertEqual(RelaunchPrompt.confirmTitle, "Quit and relaunch")
        XCTAssertEqual(RelaunchPrompt.cancelTitle, "Cancel")
    }

    /// Greptile caught this as a regression: replacing the popover with a
    /// menu left the throttle warning with no way to act on it.
    func testEveryThrottledBrowserGetsItsOwnRelaunchItem() {
        let items = StatusMenu.items(
            sessionActive: true,
            sleepHeld: true,
            machine: nil,
            actions: nil,
            throttledBrowsers: [Self.chrome, Self.arc],
            error: nil
        )
        XCTAssertEqual(items.filter { $0.kind == .relaunchBrowser(Self.chrome) }.count, 1)
        XCTAssertEqual(items.filter { $0.kind == .relaunchBrowser(Self.arc) }.count, 1)
        XCTAssertEqual(
            items.map(\.kind),
            [.info, .warning, .relaunchBrowser(Self.chrome), .relaunchBrowser(Self.arc), .separator, .settings, .quit]
        )
    }

    /// The status item cannot animate its width, so it changes once per
    /// phase change: wider for the countdown when a start is asked for, and
    /// narrow again when the session ends. Ticks of the countdown never
    /// change it (the digits are monospaced).
    @MainActor
    func testTheStatusItemWidthChangesOncePerPhaseChange() async throws {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let clock = h.clock
        let controller = StatusItemController(manager: manager, status: PlaceholderStatus(), showSettings: {}, clock: { clock.now })
        func settle() async { for _ in 0..<20 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(50)) }
        await settle()
        let idleWidth = controller.widthTarget
        let idleChanges = controller.widthTargetChangeCount

        controller.start(duration: 2 * 3600)
        let deadline = Date().addingTimeInterval(2)
        while controller.model.phase != .running, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        await settle()
        XCTAssertEqual(controller.model.phase, .running)
        XCTAssertGreaterThan(controller.widthTarget, idleWidth)
        let runningChanges = controller.widthTargetChangeCount
        XCTAssertLessThanOrEqual(runningChanges - idleChanges, 2, "the countdown arrives with one write (two at most if the live text differs from the projection)")

        clock.advance(7)
        manager.refreshCountdown()
        await settle()
        XCTAssertEqual(controller.widthTargetChangeCount, runningChanges, "a tick never changes the width")

        controller.holdToEnd()
        let endBy = Date().addingTimeInterval(2)
        while controller.model.phase != .idle, Date() < endBy { try? await Task.sleep(for: .milliseconds(10)) }
        await settle()
        XCTAssertEqual(controller.widthTarget, idleWidth)
    }

    /// While the recovery agent and pmset run, the projected countdown ticks
    /// like the live one will, and the tick stops the moment the session is
    /// confirmed and the live text takes over.
    @MainActor
    func testTheProjectedCountdownTicksWhileStartingAndStopsOnConfirmation() async {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        // The controller reads the manager's fake clock. The tick still runs
        // on the real run loop, but every tick between two clock moves reads
        // the same second, so a runner that delays or bunches ticks cannot
        // skip a value.
        let clock = h.clock
        let controller = StatusItemController(manager: manager, status: PlaceholderStatus(), showSettings: {}, clock: { clock.now })
        let gate = AsyncGate()
        h.backstop.armGate = gate
        controller.start(duration: 2 * 3600)
        await gate.waitUntilStarted()
        XCTAssertEqual(controller.model.phase, .starting)
        XCTAssertEqual(controller.model.pendingProjection?.shape, .hours)
        XCTAssertEqual(controller.model.pendingCountdown, "2:00:00")
        XCTAssertTrue(controller.pendingTickArmed)
        // Only a tick can move the text, and it moves to what the clock reads.
        clock.advance(1)
        let deadline = Date().addingTimeInterval(5)
        while controller.model.pendingCountdown == "2:00:00", Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(controller.model.pendingCountdown, "1:59:59")
        XCTAssertEqual(controller.model.phase, .starting)

        await gate.open()
        let confirmBy = Date().addingTimeInterval(2)
        while controller.model.phase != .running, Date() < confirmBy {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.model.phase, .running)
        XCTAssertFalse(controller.pendingTickArmed)
        XCTAssertNil(controller.model.pendingProjection)
        XCTAssertNil(controller.model.pendingCountdown)
        // The live text takes over at the second the projection had reached.
        XCTAssertEqual(manager.countdownText, "1:59:59")
    }

    /// A click opens the panel and another closes it; closing releases the
    /// panel and clears a start error. A click straight after the panel was
    /// dismissed from outside (it lost key as the mouse went down on the
    /// item) is that same click and must not reopen it; after a close by the
    /// item itself, the next click opens it again.
    @MainActor
    func testTheIconTogglesThePanelAndClosingReleasesIt() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let controller = StatusItemController(manager: h.makeManager(), status: PlaceholderStatus(), showSettings: {})

        controller.iconTapped()
        let panel = controller.panel
        XCTAssertNotNil(panel)
        XCTAssertTrue(controller.model.panelOpen)
        XCTAssertTrue(panel?.isVisible ?? false)

        controller.model.startError = MenuBarModel.startFailedText
        controller.iconTapped()
        XCTAssertNil(controller.panel)
        XCTAssertFalse(controller.model.panelOpen)
        XCTAssertFalse(panel?.isVisible ?? true)
        XCTAssertNil(controller.model.startError)

        controller.iconTapped()
        XCTAssertNotNil(controller.panel, "a close by the item does not swallow the next click")

        controller.panel?.resignKey()
        XCTAssertNil(controller.panel)
        controller.iconTapped()
        XCTAssertNil(controller.panel, "the click that dismissed it does not reopen it")
        controller.iconTapped()
        XCTAssertNotNil(controller.panel)
        controller.closePanel()
    }

    /// Esc, or losing key to another app, closes the panel.
    @MainActor
    func testEscOrLosingKeyClosesThePanel() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let controller = StatusItemController(manager: h.makeManager(), status: PlaceholderStatus(), showSettings: {})

        controller.openPanel()
        controller.panel?.cancelOperation(nil)
        XCTAssertNil(controller.panel)

        controller.openPanel()
        controller.panel?.resignKey()
        XCTAssertNil(controller.panel)
    }

    /// Settings from the panel closes it and opens the window.
    @MainActor
    func testSettingsFromThePanelClosesIt() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        var opened = 0
        let controller = StatusItemController(manager: h.makeManager(), status: PlaceholderStatus(), showSettings: { opened += 1 })
        controller.openPanel()
        XCTAssertNotNil(controller.panel)

        // The same path the panel's Settings button takes.
        controller.openSettings()
        XCTAssertNil(controller.panel)
        XCTAssertEqual(opened, 1)
    }

    /// The panel's end times read as a clock time today, with "tomorrow"
    /// or a weekday within the week, and with a date beyond.
    func testPanelEndTimes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = SessionPanelView.endTime(now.addingTimeInterval(60), now: now, calendar: calendar)
        XCTAssertFalse(today.contains(","), today)
        XCTAssertTrue(SessionPanelView.endTime(now.addingTimeInterval(86400), now: now, calendar: calendar).hasPrefix("tomorrow, "))
        XCTAssertTrue(SessionPanelView.endTime(now.addingTimeInterval(3 * 86400), now: now, calendar: calendar).contains(", "))
        XCTAssertTrue(SessionPanelView.endTime(now.addingTimeInterval(20 * 86400), now: now, calendar: calendar).contains(", "))
    }

    /// Return on an empty start field starts the default preset; extending
    /// has no default. Text that is not a duration, or is past the limit,
    /// runs nothing.
    func testTheCustomFieldFallsBackToTheDefaultPreset() {
        XCTAssertEqual(SessionPanelView.customEntry(text: "", defaultPreset: 4 * 3600, limit: 86400), .run(4 * 3600))
        XCTAssertEqual(SessionPanelView.customEntry(text: "  ", defaultPreset: nil, limit: 86400), .empty)
        XCTAssertEqual(SessionPanelView.customEntry(text: "1h30m", defaultPreset: 4 * 3600, limit: 86400), .run(5400))
        XCTAssertEqual(SessionPanelView.customEntry(text: "2h3x", defaultPreset: 4 * 3600, limit: 86400), .invalid)
        XCTAssertEqual(SessionPanelView.customEntry(text: "2d", defaultPreset: nil, limit: 86400), .tooLong)
    }

    /// An extension can add only up to the cap: the session never ends
    /// more than `maxDuration` from now.
    func testExtendRoomIsTheDistanceToTheCap() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let session = Session(startedAt: now.addingTimeInterval(-3600), endsAt: now.addingTimeInterval(3600))
        XCTAssertEqual(SessionPanelView.extendRoom(session: session, now: now, maxDuration: 86400), 86400 - 3600)
        let atCap = Session(startedAt: now, endsAt: now.addingTimeInterval(86400))
        XCTAssertEqual(SessionPanelView.extendRoom(session: atCap, now: now, maxDuration: 86400), 0)
    }

    func testChipsAreSpokenInFullWords() {
        XCTAssertTrue(SessionPanelView.spokenDuration(15 * 60).contains("15"))
        XCTAssertFalse(SessionPanelView.spokenDuration(15 * 60).hasSuffix("m"))
        XCTAssertTrue(SessionPanelView.spokenDuration(3600).contains("1"))
        XCTAssertNotEqual(SessionPanelView.spokenDuration(3 * 86400), chipLabel(for: 3 * 86400))
    }

    /// A start refused while the panel is closed badges the status item
    /// (wider than the bare mark) and keeps the error for the panel; opening
    /// and closing the panel clears both. The panel is never reopened by
    /// itself.
    @MainActor
    func testARefusalWhileThePanelIsClosedBadgesTheItemUntilThePanelIsSeen() async {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let controller = StatusItemController(manager: manager, status: PlaceholderStatus(), showSettings: {})
        func width() -> CGFloat {
            StatusItemController.makeHostingView(StatusRootView(model: controller.model, manager: manager, onTap: {}, onWidthChange: { _ in })).fittingSize.width
        }
        let bare = width()
        h.backstop.failArm = true

        controller.start(duration: 3600)
        let deadline = Date().addingTimeInterval(2)
        while controller.model.startError == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(controller.model.startError, MenuBarModel.startFailedText)
        XCTAssertNil(controller.panel, "the panel does not reopen by itself")
        XCTAssertGreaterThan(width(), bare, "the item carries the warning badge")

        controller.openPanel()
        XCTAssertEqual(controller.model.startError, MenuBarModel.startFailedText, "the panel shows it")
        XCTAssertEqual(width(), bare, "no badge while the panel is open")
        controller.closePanel()
        XCTAssertNil(controller.model.startError)
        XCTAssertEqual(width(), bare)
    }

    /// The click monitor for other apps exists only while the panel is open.
    @MainActor
    func testTheOutsideClickMonitorLivesOnlyWhileThePanelIsOpen() {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let controller = StatusItemController(manager: h.makeManager(), status: PlaceholderStatus(), showSettings: {})
        XCTAssertFalse(controller.watchesOutsideClicks)
        controller.openPanel()
        XCTAssertTrue(controller.watchesOutsideClicks)
        controller.closePanel()
        XCTAssertFalse(controller.watchesOutsideClicks)
    }

    /// The panel hangs under the item, centred on it, and stays inside the
    /// screen's visible area at either edge.
    @MainActor
    func testThePanelIsPlacedUnderTheItemInsideTheScreen() {
        _ = NSApplication.shared
        let panel = SessionPanel(content: NSView())
        let size = CGSize(width: 320, height: 400)
        let screen = NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
        let top = visible.maxY

        panel.place(size: size, under: NSRect(x: visible.midX - 20, y: top, width: 40, height: 24), on: screen)
        XCTAssertEqual(panel.frame.midX, visible.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.maxY, top - SessionPanel.gap, accuracy: 0.5)

        panel.place(size: size, under: NSRect(x: visible.maxX - 30, y: top, width: 40, height: 24), on: screen)
        XCTAssertLessThanOrEqual(panel.frame.maxX, visible.maxX - 8)
        panel.place(size: size, under: NSRect(x: visible.minX, y: top, width: 40, height: 24), on: screen)
        XCTAssertGreaterThanOrEqual(panel.frame.minX, visible.minX + 8)

        // Growing keeps the top edge attached to the menu bar.
        let attached = panel.frame.maxY
        panel.resize(to: CGSize(width: 320, height: 480))
        XCTAssertEqual(panel.frame.maxY, attached, accuracy: 0.5)
    }

    func testThePanelDrawsTheWarningSignAsAnIcon() {
        XCTAssertEqual(SessionPanelView.withoutWarningSign("\u{26A0} sudo: a password is required"), "sudo: a password is required")
        XCTAssertEqual(SessionPanelView.withoutWarningSign("Lid open"), "Lid open")
    }
}

/// A status source that records relaunch requests and reports nothing else.
@MainActor
@Observable
final class RecordingStatusSource: StatusSource {
    var lidClosed = false
    var batteryPercent: Int? = nil
    var isCharging = false
    var wifiSSID: String? = nil
    var lastGap: TimeInterval? = nil
    var frozenCount = 0
    var dockerPaused = false
    var throttledBrowsers: [ThrottledBrowser] = []
    var relaunchProblems: [String] = []
    var hotspotPasswordReports: [HotspotPasswordReport] = []
    private(set) var relaunched: [ThrottledBrowser] = []

    func refreshOnDemand() {}
    func refreshInstant() {}
    func instantWatts() -> Double? { nil }
    func relaunchUnthrottled(_ browser: ThrottledBrowser) { relaunched.append(browser) }
}

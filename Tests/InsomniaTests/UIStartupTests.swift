import AppKit
import XCTest
@testable import Insomnia

/// A start from the panel, from the click to the helper's answer.
///
/// The bug this pins: the status item used to switch to the running layout
/// the moment a start was asked for, before the manager had confirmed
/// anything. When the recovery agent then took seconds to refuse, the user
/// sat on an eye, a blank countdown and an inert end control with no
/// session behind them. The start now has a phase of its own, and the
/// running controls only appear for a confirmed session.
final class UIStartupTests: XCTestCase {
    @MainActor
    private struct Rig {
        let h: Harness
        let manager: SessionManager
        let controller: StatusItemController

        init() {
            _ = NSApplication.shared
            h = Harness()
            manager = h.makeManager()
            // The manager's fake clock, so the projected countdown reads the
            // same second however late a test reads it.
            let clock = h.clock
            controller = StatusItemController(manager: manager, status: PlaceholderStatus(), showSettings: {}, clock: { clock.now })
        }

        var model: MenuBarModel { controller.model }

        /// A second host over the controller's model, so what the item would
        /// draw can be measured without a live menu bar.
        func measuredWidth(_ model: MenuBarModel? = nil) -> CGFloat {
            let root = StatusRootView(model: model ?? self.model, manager: manager, onTap: {}, onWidthChange: { _ in })
            return StatusItemController.makeHostingView(root).fittingSize.width
        }
    }

    /// Spin the main actor until `condition` holds or `timeout` elapses.
    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: Success

    @MainActor
    func testAStartShowsStartingWithoutRunningControlsUntilTheManagerConfirms() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        let idleWidth = rig.measuredWidth(MenuBarModel())

        rig.controller.start(duration: 86400)
        await gate.waitUntilStarted()

        // Pending, readable, and nothing that only a live session may show.
        XCTAssertFalse(rig.manager.isActive)
        XCTAssertEqual(rig.model.phase, .starting)
        XCTAssertFalse(rig.model.phase.showsRunningControls)
        // The countdown the session will read is projected the moment the
        // start is asked for; the live one replaces it on confirmation.
        XCTAssertEqual(rig.model.pendingCountdown, "1d 0:00:00")
        XCTAssertEqual(MenuBarModel.startingText, "Starting\u{2026}")
        XCTAssertNil(rig.model.startError)
        // The host lays out the pending text, so the item is wider than the bare mark.
        XCTAssertGreaterThan(rig.measuredWidth(), idleWidth)

        await gate.open()
        let ok = await waitUntil { rig.manager.isActive && rig.model.phase == .running }
        XCTAssertTrue(ok)
        XCTAssertTrue(rig.model.phase.showsRunningControls)
        XCTAssertNil(rig.model.pendingCountdown)
        XCTAssertNil(rig.model.startError)
        XCTAssertEqual(rig.manager.countdownText, "1d 0:00:00")
        XCTAssertEqual(rig.h.backstop.arms, 1)
    }

    // MARK: Failure

    @MainActor
    func testImmediateHelperFailureGoesBackToIdleWithAConciseError() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        rig.h.backstop.failArm = true

        rig.controller.start(duration: 86400)
        let ok = await waitUntil { rig.model.phase == .idle && rig.model.startError != nil }
        XCTAssertTrue(ok)

        XCTAssertFalse(rig.manager.isActive)
        XCTAssertNil(rig.model.pendingCountdown)
        XCTAssertFalse(rig.controller.pendingTickArmed)
        // Concise in the panel; the manager keeps the full message for the
        // status lines and the menu.
        XCTAssertEqual(rig.model.startError, MenuBarModel.startFailedText)
        XCTAssertEqual(rig.manager.lastError, "could not arm backstop: fake launchd refused")
        // No countdown; with the panel closed, the mark carries the warning
        // badge until the panel is opened.
        XCTAssertGreaterThan(rig.measuredWidth(), rig.measuredWidth(MenuBarModel()))
    }

    @MainActor
    func testDelayedHelperFailureLeavesStartingThenGoesIdle() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.h.backstop.failArm = true

        rig.controller.start(duration: 86400)
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.model.phase, .starting)
        XCTAssertNil(rig.model.startError)

        await gate.open()
        let ok = await waitUntil { rig.model.phase == .idle }
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.model.startError, MenuBarModel.startFailedText)
        XCTAssertFalse(rig.manager.isActive)
    }

    @MainActor
    func testFailureThenRetrySucceedsAndClearsTheError() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        rig.h.backstop.failArm = true
        rig.controller.start(duration: 86400)
        var ok = await waitUntil { rig.model.startError != nil }
        XCTAssertTrue(ok)

        rig.h.backstop.failArm = false
        rig.controller.start(duration: 86400)
        // The error goes with the retry, not only with its success.
        XCTAssertNil(rig.model.startError)
        ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)
        XCTAssertTrue(rig.manager.isActive)
        XCTAssertNil(rig.model.startError)
        XCTAssertEqual(rig.manager.countdownText, "1d 0:00:00")
    }

    // MARK: Pending interactions

    @MainActor
    func testRepeatStartsExtendsAndEndsWhilePendingAreIgnored() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.controller.start(duration: 86400)
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.model.phase, .starting)

        // Another start, an extend, the end control: none of them may start
        // a second session or leave the pending phase.
        rig.controller.start(duration: 3600)
        rig.controller.extend(by: 3600)
        rig.controller.holdToEnd()
        await settleQueuedRequests()
        XCTAssertEqual(rig.model.phase, .starting)
        XCTAssertFalse(rig.manager.isActive)

        await gate.open()
        let ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.h.backstop.arms, 1)
        XCTAssertEqual(rig.h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
        XCTAssertEqual(rig.manager.countdownText, "1d 0:00:00")
    }

    /// Two extends in a row, the second asked for while the first is still
    /// waiting on the helper. The manager answers them in order, so the
    /// first one's completion lands while the second is still pending; it
    /// must not clear what the second is showing.
    @MainActor
    func testAnOlderExtendCompletionDoesNotClearTheNewerPendingProjection() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        var ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)

        let first = AsyncGate()
        rig.h.backstop.armGate = first
        rig.controller.extend(by: 3600)
        await first.waitUntilStarted()
        XCTAssertEqual(rig.model.phase, .running)
        XCTAssertNotNil(rig.model.pendingCountdown)

        let second = AsyncGate()
        rig.h.backstop.armGate = second
        rig.controller.extend(by: 2 * 3600)
        await settleQueuedRequests()
        XCTAssertEqual(rig.model.phase, .running)
        let projection = rig.model.pendingCountdown
        XCTAssertNotNil(projection)

        await first.open()
        await second.waitUntilStarted()
        await settleQueuedRequests()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.manager.countdownText, "2:00:00")
        XCTAssertEqual(rig.model.pendingCountdown, projection)
        XCTAssertEqual(rig.model.phase, .running)

        await second.open()
        ok = await waitUntil { rig.model.pendingCountdown == nil }
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.manager.countdownText, "4:00:00")
        XCTAssertEqual(rig.model.phase, .running)
    }

    // MARK: Running controls

    /// The countdown is for a confirmed session only, and `.running` on its
    /// own does not prove one: the phase can lag the manager by a hop when a
    /// session ends. In that window the item must not show a countdown for
    /// a session that is gone.
    @MainActor
    func testRunningControlsNeedBothTheRunningPhaseAndALiveSession() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        XCTAssertEqual(rig.model.phase, .idle)
        let idleWidth = rig.measuredWidth()

        rig.model.phase = .running
        XCTAssertFalse(rig.manager.isActive)
        XCTAssertTrue(rig.model.phase.showsRunningControls)
        XCTAssertEqual(rig.measuredWidth(), idleWidth)

        await rig.manager.start(duration: 3600)
        let ok = await waitUntil { rig.manager.isActive && rig.model.phase == .running }
        XCTAssertTrue(ok)
        XCTAssertGreaterThan(rig.measuredWidth(), idleWidth)
    }

    // MARK: Pure transitions

    @MainActor
    func testManagerChangesMoveStartingToRunningAndLeaveAFailedStartToTheController() {
        XCTAssertEqual(StatusItemController.phase(forActive: true, phase: .starting), .running)
        XCTAssertEqual(StatusItemController.phase(forActive: true, phase: .idle), .running)
        XCTAssertEqual(StatusItemController.phase(forActive: false, phase: .running), .idle)
        XCTAssertNil(StatusItemController.phase(forActive: false, phase: .starting))
        XCTAssertNil(StatusItemController.phase(forActive: true, phase: .running))
        XCTAssertFalse(MenuBarModel.Phase.starting.showsRunningControls)
        XCTAssertFalse(MenuBarModel.Phase.idle.showsRunningControls)
        XCTAssertTrue(MenuBarModel.Phase.running.showsRunningControls)
    }

    /// An extend keeps the running controls up while it is in flight, and
    /// shows the new end at once.
    @MainActor
    func testExtendStaysOnTheRunningControlsWhileInFlight() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        var ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate

        rig.controller.extend(by: 3600)
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.model.phase, .running)
        XCTAssertEqual(rig.model.pendingCountdown, "2:00:00")

        await gate.open()
        ok = await waitUntil { rig.model.pendingCountdown == nil }
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.model.phase, .running)
        XCTAssertEqual(rig.manager.countdownText, "2:00:00")
    }

    /// The user ends the session while an extend is still waiting on the
    /// helper. The manager abandons the extend and ends; the item goes idle
    /// and stays there, with no start error for an extend that was never a
    /// start.
    @MainActor
    func testEndingTheSessionWhileAnExtendIsPendingLeavesTheItemIdleWithoutAnError() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        var ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.controller.extend(by: 3600)
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.model.phase, .running)

        rig.controller.holdToEnd()
        await settleQueuedRequests()
        await gate.open()
        ok = await waitUntil { !rig.manager.isActive && rig.model.phase == .idle }
        XCTAssertTrue(ok)
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(rig.manager.isActive)
        XCTAssertEqual(rig.model.phase, .idle)
        XCTAssertNil(rig.model.startError)
        XCTAssertNil(rig.model.pendingCountdown)
        XCTAssertEqual(rig.manager.countdownText, "")
    }

    /// The helper refuses an extend. The manager keeps the session and its
    /// old deadline, and the item keeps showing them, with no start error,
    /// because nothing about the session changed.
    @MainActor
    func testAHelperRefusedExtendKeepsTheLiveSessionAndItsOldDeadlineOnScreen() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        var ok = await waitUntil { rig.model.phase == .running }
        XCTAssertTrue(ok)
        let endsAt = rig.manager.session?.endsAt
        XCTAssertNotNil(endsAt)

        rig.h.backstop.failArm = true
        rig.controller.extend(by: 3600)
        XCTAssertNotNil(rig.model.pendingCountdown)
        ok = await waitUntil { rig.model.pendingCountdown == nil }
        XCTAssertTrue(ok)
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(rig.manager.isActive)
        XCTAssertEqual(rig.manager.session?.endsAt, endsAt)
        XCTAssertEqual(rig.manager.countdownText, "1:00:00")
        XCTAssertEqual(rig.manager.lastError, "could not confirm backstop: fake launchd refused")
        XCTAssertEqual(rig.model.phase, .running)
        XCTAssertNil(rig.model.startError)
    }
}

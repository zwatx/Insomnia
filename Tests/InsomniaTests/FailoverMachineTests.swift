import XCTest
@testable import Insomnia

final class RecordingHotspotJoiner: HotspotJoining, @unchecked Sendable {
    struct Call: Equatable {
        let ssid: String
        let password: String
        let interfaceName: String
    }

    struct Refused: Error {}

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _inRange: Set<String>?
    private var _refusing: Set<String> = []
    var calls: [Call] { lock.withLock { _calls } }
    /// The networks a scan finds; nil finds every one.
    var inRange: Set<String>? {
        get { lock.withLock { _inRange } }
        set { lock.withLock { _inRange = newValue } }
    }
    /// Networks whose join throws.
    var refusing: Set<String> {
        get { lock.withLock { _refusing } }
        set { lock.withLock { _refusing = newValue } }
    }

    func join(ssid: String, password: String, interfaceName: String) async throws -> Bool {
        let (found, refused) = lock.withLock {
            _calls.append(Call(ssid: ssid, password: password, interfaceName: interfaceName))
            return (_inRange?.contains(ssid) ?? true, _refusing.contains(ssid))
        }
        if refused { throw Refused() }
        return found
    }
}

final class FailoverMachineTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testShortBlipDoesNotJoin() {
        var m = FailoverMachine()
        XCTAssertEqual(m.pathUnsatisfied(at: t0), [.scheduleRetry(after: 5)])
        // Satisfied again after 3 s: the driver cancels the timer; the
        // machine reports the recovery and no join ever happened.
        XCTAssertEqual(m.pathSatisfied(at: t0.addingTimeInterval(3)), [.recovered(start: t0, gap: 3)])
        XCTAssertFalse(m.inOutage)
        XCTAssertEqual(m.joins, 0)
        // A stale timer firing after recovery is ignored.
        XCTAssertEqual(m.timerFired(at: t0.addingTimeInterval(5)), [])
    }

    func testTimerBeforeInitialDelayDoesNotJoin() {
        var m = FailoverMachine()
        XCTAssertEqual(m.pathUnsatisfied(at: t0), [.scheduleRetry(after: 5)])
        XCTAssertEqual(m.timerFired(at: t0.addingTimeInterval(4.999)), [])
        XCTAssertEqual(
            m.timerFired(at: t0.addingTimeInterval(5)),
            [.joinHotspot, .scheduleRetry(after: 5)]
        )
    }

    func testLongOutageJoinsThenBacksOff() {
        var m = FailoverMachine()
        XCTAssertEqual(m.pathUnsatisfied(at: t0), [.scheduleRetry(after: 5)])
        var t = t0.addingTimeInterval(5)
        var delays: [TimeInterval] = []
        for _ in 0..<7 {
            let out = m.timerFired(at: t)
            XCTAssertEqual(out.first, .joinHotspot)
            guard case let .scheduleRetry(after)? = out.last else { return XCTFail("expected retry") }
            delays.append(after)
            t = t.addingTimeInterval(after)
        }
        XCTAssertEqual(delays, [5, 10, 20, 30, 30, 30, 30])
        XCTAssertEqual(m.joins, 7)
        let out = m.pathSatisfied(at: t)
        XCTAssertEqual(out, [.recovered(start: t0, gap: t.timeIntervalSince(t0))])
        XCTAssertEqual(m.joins, 0)
    }

    func testRepeatedUnsatisfiedDuringOutageIsIgnored() {
        var m = FailoverMachine()
        _ = m.pathUnsatisfied(at: t0)
        XCTAssertEqual(m.pathUnsatisfied(at: t0.addingTimeInterval(1)), [])
        XCTAssertEqual(m.outageStart, t0)
    }

    func testSatisfiedWithoutOutageIsIgnored() {
        var m = FailoverMachine()
        XCTAssertEqual(m.pathSatisfied(at: t0), [])
    }

    func testRecoveryBelowThresholdNoNudge() {
        let c = Config()  // nudgeThreshold 90
        XCTAssertFalse(60 >= c.nudgeThreshold)
        XCTAssertTrue(90 >= c.nudgeThreshold)
        XCTAssertTrue(130 >= c.nudgeThreshold)
    }

    func testLogLineFormat() {
        let end = t0.addingTimeInterval(130)
        XCTAssertEqual(
            FailoverMachine.logLine(start: t0, end: end, gap: 130),
            "2027-01-15T08:02:10Z outage start=2027-01-15T08:00:00Z end=2027-01-15T08:02:10Z gap=130s"
        )
    }

    func testHumanGap() {
        XCTAssertEqual(FailoverMachine.humanGap(130), "2m 10s")
        XCTAssertEqual(FailoverMachine.humanGap(45), "45s")
        XCTAssertEqual(FailoverMachine.humanGap(3723), "1h 2m 3s")
        XCTAssertEqual(FailoverMachine.humanGap(120), "2m")
        XCTAssertEqual(FailoverMachine.humanGap(0), "0s")
    }
}

@MainActor
final class NetworkFailoverDriverTests: XCTestCase {
    var home: TempHome!

    override func setUp() async throws { home = TempHome() }
    override func tearDown() async throws { home.destroy() }

    /// Runs the machine through the real driver's recovery path via the
    /// `onRecovered`/nudge/notify plumbing by exercising a NetworkFailover
    /// whose tmux runner is a fake. The NWPathMonitor itself is not started.
    func testRecoveryAboveThresholdNudgesAndNotifies() async throws {
        let nudged = Locked<[String]>([])
        let nudge = TmuxNudge { target, _ in
            nudged.value.append(target)
            return true
        }
        let notifier = RecordingNotifier()
        var config = Config()
        config.tmuxTargets = ["agents:0.0", "agents:0.1"]
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let n = NetworkFailover(paths: home.paths, keychain: FakeKeychainStore(), nudge: nudge, notifier: notifier, clock: { clock.now }) { config }
        let gaps = Locked<[TimeInterval]>([])
        n.onRecovered = { gaps.value.append($0) }

        await n.simulate(satisfied: false)
        clock.advance(130)
        await n.simulate(satisfied: true)

        XCTAssertEqual(nudged.value, ["agents:0.0", "agents:0.1"])
        XCTAssertEqual(notifier.posts.count, 1)
        XCTAssertEqual(notifier.posts[0].body, "Network was down 2m 10s. Nudged 2 tmux panes. Check GUI agents.")
        XCTAssertEqual(gaps.value, [130])
        XCTAssertEqual(n.lastGap, 130)
        let log = try String(contentsOf: home.paths.handoffsLog, encoding: .utf8)
        XCTAssertTrue(log.contains("gap=130s"), log)
    }

    /// Whether Enter follows `continue` is read from the config at nudge
    /// time and handed to the runner; the default is no Enter.
    func testNudgePassesTheEnterSettingFromConfig() async throws {
        for pressEnter in [false, true] {
            let seen = Locked<[Bool]>([])
            let nudge = TmuxNudge { _, enter in
                seen.value.append(enter)
                return true
            }
            var config = Config()
            config.tmuxTargets = ["agents:0.0"]
            config.tmuxNudgePressesEnter = pressEnter
            let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
            let n = NetworkFailover(paths: home.paths, keychain: FakeKeychainStore(), nudge: nudge, notifier: RecordingNotifier(), clock: { clock.now }) { config }

            await n.simulate(satisfied: false)
            clock.advance(130)
            await n.simulate(satisfied: true)

            XCTAssertEqual(seen.value, [pressEnter])
        }
    }

    func testRecoveryBelowThresholdLogsOnly() async throws {
        let nudged = Locked<[String]>([])
        let nudge = TmuxNudge { target, _ in
            nudged.value.append(target)
            return true
        }
        let notifier = RecordingNotifier()
        var config = Config()
        config.tmuxTargets = ["agents:0.0"]
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let n = NetworkFailover(paths: home.paths, keychain: FakeKeychainStore(), nudge: nudge, notifier: notifier, clock: { clock.now }) { config }

        await n.simulate(satisfied: false)
        clock.advance(20)
        await n.simulate(satisfied: true)

        XCTAssertEqual(nudged.value, [])
        XCTAssertEqual(notifier.posts.count, 0)
        XCTAssertEqual(n.lastGap, 20)
        let log = try String(contentsOf: home.paths.handoffsLog, encoding: .utf8)
        XCTAssertTrue(log.contains("gap=20s"), log)
    }

    func testRecoveryAtThresholdNudgesAndNotifies() async throws {
        let nudged = Locked<[String]>([])
        let nudge = TmuxNudge { target, _ in
            nudged.value.append(target)
            return true
        }
        let notifier = RecordingNotifier()
        var config = Config()
        config.nudgeThreshold = 90
        config.tmuxTargets = ["agents:0.0"]
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let n = NetworkFailover(paths: home.paths, keychain: FakeKeychainStore(), nudge: nudge, notifier: notifier, clock: { clock.now }) { config }

        await n.simulate(satisfied: false)
        clock.advance(90)
        await n.simulate(satisfied: true)

        XCTAssertEqual(nudged.value, ["agents:0.0"])
        XCTAssertEqual(notifier.posts.count, 1)
    }

    func testHotspotJoinUsesInjectedJoiner() async throws {
        let keychain = FakeKeychainStore()
        try keychain.set(service: KeychainStore.service, account: "Phone", value: "top secret")
        let joiner = RecordingHotspotJoiner()
        let n = driver(keychain: keychain, joiner: joiner, notifier: RecordingNotifier(), clock: FakeClock(Date()))

        await n.joinHotspot()

        XCTAssertEqual(
            joiner.calls,
            [.init(ssid: "Phone", password: "top secret", interfaceName: "en0")]
        )
        XCTAssertEqual(n.passwordReports, [])
    }

    /// The networks are tried best first, and the first one joined ends
    /// the retry: one out of range is passed over, and one ranked below
    /// the joined one is not tried.
    func testTheFirstRankedNetworkInRangeIsJoined() async throws {
        let keychain = try Self.keychain(["Phone": "p", "Office": "o", "Cafe": "c"])
        let joiner = RecordingHotspotJoiner()
        joiner.inRange = ["Office", "Cafe"]
        let n = driver(keychain: keychain, joiner: joiner, notifier: RecordingNotifier(), clock: FakeClock(Date()), hotspots: Locked(["Phone", "Office", "Cafe"]))

        await n.joinHotspot()

        XCTAssertEqual(joiner.calls.map(\.ssid), ["Phone", "Office"])
        XCTAssertEqual(joiner.calls.map(\.password), ["p", "o"])
    }

    /// A join that throws is passed over like one out of range.
    func testAJoinThatFailsFallsThroughToTheNextNetwork() async throws {
        let keychain = try Self.keychain(["Phone": "p", "Office": "o"])
        let joiner = RecordingHotspotJoiner()
        joiner.refusing = ["Phone"]
        let n = driver(keychain: keychain, joiner: joiner, notifier: RecordingNotifier(), clock: FakeClock(Date()), hotspots: Locked(["Phone", "Office"]))

        await n.joinHotspot()

        XCTAssertEqual(joiner.calls.map(\.ssid), ["Phone", "Office"])
    }

    /// A network with no saved password is skipped, reported and notified
    /// once per outage, and the next one is still tried.
    func testANetworkWithoutAPasswordIsSkippedAndTheNextIsTried() async throws {
        let keychain = try Self.keychain(["Office": "o"])
        let joiner = RecordingHotspotJoiner()
        joiner.inRange = []
        let notifier = RecordingNotifier()
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let n = driver(keychain: keychain, joiner: joiner, notifier: notifier, clock: clock, hotspots: Locked(["Phone", "Office"]))
        let published = Locked<[[HotspotPasswordReport]]>([])
        n.onPasswordReports = { published.value.append($0) }

        await n.simulate(satisfied: false)
        for _ in 0..<3 {
            clock.advance(30)
            await n.fireTimer().value
        }

        XCTAssertEqual(joiner.calls.map(\.ssid), ["Office", "Office", "Office"])
        XCTAssertEqual(n.passwordReports, [HotspotPasswordReport(ssid: "Phone", problem: .missing)])
        XCTAssertEqual(published.value, [[HotspotPasswordReport(ssid: "Phone", problem: .missing)]])
        XCTAssertEqual(notifier.posts.map(\.title), ["Fallback network skipped"])
        XCTAssertEqual(notifier.posts.map(\.body), ["No password is saved for \u{201C}Phone\u{201D}. Enter it in Settings."])
        n.stop()
    }

    /// Several skipped networks are each reported, in rank order, and each
    /// notified once.
    func testSkippedNetworksAreReportedInRankOrder() async throws {
        let keychain = FakeKeychainStore()
        try keychain.set(service: KeychainStore.service, account: "Office", value: "old build's secret")
        keychain.unreadable = ["\(KeychainStore.service)/Office"]
        let notifier = RecordingNotifier()
        let n = driver(keychain: keychain, joiner: RecordingHotspotJoiner(), notifier: notifier, clock: FakeClock(Date()), hotspots: Locked(["Phone", "Office"]))

        await n.joinHotspot()
        await n.joinHotspot()

        XCTAssertEqual(n.passwordReports, [
            HotspotPasswordReport(ssid: "Phone", problem: .missing),
            HotspotPasswordReport(ssid: "Office", problem: .unreadable),
        ])
        XCTAssertEqual(n.passwordReports.last?.menuLine, "\u{26A0} Password for \u{201C}Office\u{201D} unreadable by this build: enter it again in Settings")
        XCTAssertEqual(notifier.posts.map(\.body), [
            HotspotPasswordProblem.missing.explanation(for: "Phone"),
            HotspotPasswordProblem.unreadable.explanation(for: "Office"),
        ])
    }

    /// A network taken off the list loses its report at the next join,
    /// and a reordered list reorders the reports.
    func testReportsFollowTheList() async throws {
        let hotspots = Locked(["Phone", "Office", "Cafe"])
        let n = driver(keychain: FakeKeychainStore(), joiner: RecordingHotspotJoiner(), notifier: RecordingNotifier(), clock: FakeClock(Date()), hotspots: hotspots)

        await n.joinHotspot()
        XCTAssertEqual(n.passwordReports.map(\.ssid), ["Phone", "Office", "Cafe"])

        hotspots.value = ["Cafe", "Phone"]
        await n.joinHotspot()
        XCTAssertEqual(n.passwordReports.map(\.ssid), ["Cafe", "Phone"])
    }

    /// Saving a network's password in Settings clears its report at once
    /// and re-arms its notification; the other networks' reports stay.
    func testSavingAPasswordClearsThatReportAndRearmsItsNotification() async throws {
        let keychain = FakeKeychainStore()
        let joiner = RecordingHotspotJoiner()
        let notifier = RecordingNotifier()
        let n = driver(keychain: keychain, joiner: joiner, notifier: notifier, clock: FakeClock(Date()), hotspots: Locked(["Phone", "Office"]))

        await n.joinHotspot()
        XCTAssertEqual(n.passwordReports.map(\.ssid), ["Phone", "Office"])
        n.passwordChanged(ssid: " Phone ")
        XCTAssertEqual(n.passwordReports.map(\.ssid), ["Office"])

        try keychain.set(service: KeychainStore.service, account: "Phone", value: "pw")
        await n.joinHotspot()
        XCTAssertEqual(joiner.calls.map(\.password), ["pw"])
        XCTAssertEqual(notifier.posts.count, 2)

        try keychain.delete(service: KeychainStore.service, account: "Phone")
        joiner.inRange = []
        await n.joinHotspot()
        XCTAssertEqual(n.passwordReports.map(\.ssid), ["Phone", "Office"])
        XCTAssertEqual(notifier.posts.count, 3, "Phone's problem returned after a save, so it is notified again; Office's is not")
    }

    /// stop() ends the session: the reports go (and with them the menu
    /// lines), and the once-per-outage guard does not outlive the session.
    func testStopClearsTheReportsAndRearmsTheNotification() async throws {
        let notifier = RecordingNotifier()
        let n = driver(keychain: FakeKeychainStore(), joiner: RecordingHotspotJoiner(), notifier: notifier, clock: FakeClock(Date()))
        let published = Locked<[[HotspotPasswordReport]]>([])
        n.onPasswordReports = { published.value.append($0) }

        await n.joinHotspot()
        await n.joinHotspot()
        XCTAssertEqual(notifier.posts.count, 1)
        n.stop()
        XCTAssertEqual(n.passwordReports, [])
        XCTAssertEqual(published.value, [[HotspotPasswordReport(ssid: "Phone", problem: .missing)], []])
        await n.joinHotspot()
        XCTAssertEqual(notifier.posts.count, 2)
    }

    /// A second outage in the same session is notified again: recovery
    /// re-arms the once-per-outage guard.
    func testANewOutageAfterRecoveryIsNotifiedAgain() async throws {
        let joiner = RecordingHotspotJoiner()
        let notifier = RecordingNotifier()
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let n = driver(keychain: FakeKeychainStore(), joiner: joiner, notifier: notifier, clock: clock)
        func skipped() -> Int { notifier.posts.filter { $0.title == "Fallback network skipped" }.count }

        await n.simulate(satisfied: false)
        for _ in 0..<2 {
            clock.advance(30)
            await n.fireTimer().value
        }
        XCTAssertEqual(skipped(), 1)

        clock.advance(30)
        await n.simulate(satisfied: true)
        XCTAssertEqual(skipped(), 1, "recovery itself reports nothing about the password")

        await n.simulate(satisfied: false)
        clock.advance(30)
        await n.fireTimer().value
        XCTAssertEqual(skipped(), 2)
        XCTAssertEqual(joiner.calls, [])
        n.stop()
    }

    /// A join whose keychain read waits behind a save in Settings (stuck
    /// on a keychain dialog) does not hold up stop(), and once the session
    /// has ended the read's answer neither joins nor reports anything.
    func testAJoinWaitingBehindABlockedSaveDoesNothingAfterTheSessionEnds() async throws {
        let keychain = BlockingKeychain(items: ["\(KeychainStore.service)/Phone": "old"])
        let blocked = try await outageWithAJoinBehindABlockedSave(keychain: keychain, savingFor: "Phone")

        blocked.driver.stop()
        XCTAssertTrue(keychain.isWaiting, "stop() ran while the save was still waiting")
        keychain.release()
        _ = await blocked.saving.value
        await blocked.tick.value

        XCTAssertEqual(blocked.joiner.calls, [])
        XCTAssertEqual(blocked.notifier.posts.map(\.title), [])
        XCTAssertEqual(blocked.driver.passwordReports, [])
        XCTAssertFalse(keychain.gaveUp)
    }

    /// Wi-Fi recovers while a join's keychain read waits behind a save in
    /// Settings. Once the save is answered the read finds the password,
    /// but the outage is over: nothing joins, so the recovered connection
    /// is not moved, no lower-ranked network is tried, and the retry the
    /// tick queued after the join is not scheduled.
    func testAJoinWaitingBehindABlockedSaveDoesNothingAfterWiFiRecovers() async throws {
        let keychain = BlockingKeychain(items: ["\(KeychainStore.service)/Phone": "old", "\(KeychainStore.service)/Office": "o"])
        let blocked = try await outageWithAJoinBehindABlockedSave(keychain: keychain, savingFor: "Phone", hotspots: ["Phone", "Office"])

        await blocked.driver.simulate(satisfied: true)
        XCTAssertTrue(keychain.isWaiting, "Wi-Fi recovered while the save was still waiting")
        keychain.release()
        _ = await blocked.saving.value
        await blocked.tick.value

        XCTAssertEqual(blocked.joiner.calls, [])
        XCTAssertNil(blocked.driver.retryTimer, "a retry was scheduled after the outage ended")
        XCTAssertEqual(blocked.notifier.posts.map(\.title), [])
        XCTAssertEqual(blocked.driver.passwordReports, [])
        XCTAssertEqual(blocked.driver.lastGap, 30)
        XCTAssertFalse(keychain.gaveUp)
        blocked.driver.stop()
    }

    /// Settings removes the network while a join's keychain read for it
    /// waits behind a save. The read's answer is about a network no longer
    /// on the list: it is neither joined nor reported, and the next
    /// network is still tried.
    func testANetworkRemovedDuringItsReadIsNeitherJoinedNorReported() async throws {
        let keychain = BlockingKeychain(items: ["\(KeychainStore.service)/Office": "o"])
        let blocked = try await outageWithAJoinBehindABlockedSave(keychain: keychain, savingFor: "Cafe", hotspots: ["Phone", "Office"])

        blocked.hotspots.value = ["Office"]
        keychain.release()
        _ = await blocked.saving.value
        await blocked.tick.value

        XCTAssertEqual(blocked.joiner.calls.map(\.ssid), ["Office"])
        XCTAssertEqual(blocked.notifier.posts.map(\.title), [])
        XCTAssertEqual(blocked.driver.passwordReports, [])
        XCTAssertNotNil(blocked.driver.retryTimer, "the retry is still scheduled")
        XCTAssertFalse(keychain.gaveUp)
        blocked.driver.stop()
    }

    private struct BlockedJoin {
        let driver: NetworkFailover
        let saving: Task<String?, Never>
        let tick: Task<Void, Never>
        let joiner: RecordingHotspotJoiner
        let notifier: RecordingNotifier
        let clock: FakeClock
        /// The ranked networks, `hotspots` until a test changes them.
        let hotspots: Locked<[String]>
    }

    /// A save for `ssid` blocked inside `keychain`, then an outage whose
    /// first join has started and queued its read behind that save.
    private func outageWithAJoinBehindABlockedSave(keychain: BlockingKeychain, savingFor ssid: String, hotspots ranked: [String] = ["Phone"]) async throws -> BlockedJoin {
        let queue = KeychainQueue()
        let store = KeychainHotspotSecretStore(keychain: keychain, queue: queue)
        let saving = Task { await SettingsView.storePassword("new", for: ssid, in: store) }
        await fulfillment(of: [keychain.entered], timeout: 5)

        let joiner = RecordingHotspotJoiner()
        let notifier = RecordingNotifier()
        let clock = FakeClock(Date(timeIntervalSince1970: 1_800_000_000))
        let joining = expectation(description: "the join started")
        joining.assertForOverFulfill = false
        let hotspots = Locked(ranked)
        let n = NetworkFailover(
            paths: home.paths,
            keychain: keychain,
            keychainQueue: queue,
            hotspotJoiner: joiner,
            notifier: notifier,
            wifiInterface: "en0",
            clock: { clock.now }
        ) {
            joining.fulfill()
            var config = Config()
            config.hotspots = hotspots.value
            return config
        }
        await n.simulate(satisfied: false)
        clock.advance(30)
        let tick = n.fireTimer()
        await fulfillment(of: [joining], timeout: 5)
        return BlockedJoin(driver: n, saving: saving, tick: tick, joiner: joiner, notifier: notifier, clock: clock, hotspots: hotspots)
    }

    private func driver(
        keychain: FakeKeychainStore,
        joiner: RecordingHotspotJoiner,
        notifier: RecordingNotifier,
        clock: FakeClock,
        hotspots: Locked<[String]> = Locked(["Phone"])
    ) -> NetworkFailover {
        NetworkFailover(
            paths: home.paths,
            keychain: keychain,
            hotspotJoiner: joiner,
            notifier: notifier,
            wifiInterface: "en0",
            clock: { clock.now }
        ) {
            var config = Config()
            config.hotspots = hotspots.value
            return config
        }
    }

    private static func keychain(_ passwords: [String: String]) throws -> FakeKeychainStore {
        let keychain = FakeKeychainStore()
        for (ssid, password) in passwords {
            try keychain.set(service: KeychainStore.service, account: ssid, value: password)
        }
        return keychain
    }
}

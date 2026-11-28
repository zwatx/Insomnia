import Security
import XCTest
@testable import Insomnia

/// What a fallback network's row in Settings says about its password, as
/// pure functions: no window, no status item, no keychain.
@MainActor
final class SettingsPasswordNoticeTests: XCTestCase {
    private struct Boom: LocalizedError {
        var errorDescription: String? { "boom" }
    }

    func testAReadSaysWhetherThePasswordIsSavedOrWhyNot() async {
        let saved = await SettingsView.checkedState { "pw" }
        XCTAssertEqual(saved, .saved)

        let missing = await SettingsView.checkedState { nil }
        XCTAssertEqual(missing, .problem(.missing))

        let unreadable = await SettingsView.checkedState { throw KeychainError(status: errSecInteractionNotAllowed) }
        XCTAssertEqual(unreadable, .problem(.unreadable))

        let other = await SettingsView.checkedState { throw Boom() }
        XCTAssertEqual(other, .problem(.error("boom")))
    }

    /// A problem the failover hit this session wins over the window's own
    /// read, which may have come before it; without one the read is shown.
    func testAReportedProblemWinsOverTheWindowsRead() {
        XCTAssertEqual(SettingsView.passwordState(checked: .saved, reported: .unreadable), .problem(.unreadable))
        XCTAssertEqual(SettingsView.passwordState(checked: .saved, reported: nil), .saved)
        XCTAssertEqual(SettingsView.passwordState(checked: nil, reported: nil), .checking)
    }

    func testTheRowCopy() {
        XCTAssertEqual(HotspotPasswordState.saved.text, "Password saved")
        XCTAssertEqual(HotspotPasswordState.problem(.missing).text, "No password saved")
        XCTAssertTrue(HotspotPasswordState.problem(.unreadable).text.contains("Set it again"))
        XCTAssertTrue(HotspotPasswordState.problem(.missing).isProblem)
        XCTAssertFalse(HotspotPasswordState.saved.isProblem)
    }
}

/// A save in Settings can wait on a keychain dialog for as long as the user
/// leaves it open. These hold one open (`BlockingKeychain`) and check that
/// the main actor's safety work runs meanwhile. No real keychain is used.
@MainActor
final class SettingsPasswordSaveTests: XCTestCase {
    private var h: Harness!

    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.home.destroy() }

    /// The battery floor ends the session while the save waits.
    func testTheEndFloorRunsWhileASaveWaitsOnTheKeychain() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let keychain = BlockingKeychain()
        let store = KeychainHotspotSecretStore(keychain: keychain, queue: KeychainQueue())
        let saving = Task { await SettingsView.storePassword("pw", for: "Phone", in: store) }
        await fulfillment(of: [keychain.entered], timeout: 5)

        let floor = FloorRuleDriver(manager: m, notifier: h.notifier)
        await floor.run(battery: .percent(8), isCharging: false, thermal: .nominal, lidClosed: false)

        XCTAssertFalse(m.isActive, "the end floor ended the session")
        XCTAssertTrue(keychain.isWaiting, "while the save was still waiting")
        XCTAssertEqual(h.guardFake.calls.last, "disablesleep 0")
        keychain.release()
        let failure = await saving.value
        XCTAssertNil(failure)
        XCTAssertFalse(keychain.gaveUp)
        XCTAssertEqual(try keychain.get(service: KeychainStore.service, account: "Phone"), "pw")
    }

    /// End from the menu while removing a network's password waits on the
    /// keychain: the delete of another build's item can wait on a dialog
    /// the same way.
    func testEndRunsWhileADeleteWaitsOnTheKeychain() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let keychain = BlockingKeychain(blocking: .delete, items: ["\(KeychainStore.service)/Phone": "old"])
        let store = KeychainHotspotSecretStore(keychain: keychain, queue: KeychainQueue())
        let deleting = Task { try await store.delete("Phone") }
        await fulfillment(of: [keychain.entered], timeout: 5)

        _ = await m.end(reason: .user)

        XCTAssertFalse(m.isActive, "End ended the session")
        XCTAssertTrue(keychain.isWaiting, "while the delete was still waiting")
        XCTAssertEqual(h.guardFake.calls.last, "disablesleep 0")
        keychain.release()
        try await deleting.value
        XCTAssertFalse(keychain.gaveUp)
        XCTAssertNil(try keychain.get(service: KeychainStore.service, account: "Phone"))
    }

    /// Each network's password is its own keychain item, under its
    /// trimmed SSID: saving one leaves the others alone.
    func testEachNetworkHasItsOwnItem() async throws {
        let keychain = FakeKeychainStore()
        let store = KeychainHotspotSecretStore(keychain: keychain, queue: KeychainQueue())

        try await store.save("one", for: " Phone ")
        try await store.save("two", for: "Office")
        try await store.save("uno", for: "Phone")

        XCTAssertEqual(try keychain.get(service: KeychainStore.service, account: "Phone"), "uno")
        XCTAssertEqual(try keychain.get(service: KeychainStore.service, account: "Office"), "two")
        let peeked = try await store.peek("Office")
        XCTAssertEqual(peeked, "two")
        try await store.delete("Phone")
        XCTAssertNil(try keychain.get(service: KeychainStore.service, account: "Phone"))
        XCTAssertEqual(try keychain.get(service: KeychainStore.service, account: "Office"), "two")
    }

    /// A failed save says why.
    func testAFailedSaveReturnsTheNotice() async {
        final class Refusing: KeychainStoring, @unchecked Sendable {
            func get(service: String, account: String) throws -> String? { nil }
            func set(service: String, account: String, value: String) throws { throw KeychainError(status: errSecUserCanceled) }
            func delete(service: String, account: String) throws {}
        }
        let store = KeychainHotspotSecretStore(keychain: Refusing(), queue: KeychainQueue())

        let failure = await SettingsView.storePassword("pw", for: "Phone", in: store)

        XCTAssertEqual(failure, "Could not save the password: \(KeychainError(status: errSecUserCanceled).localizedDescription)")
    }
}

/// The fake the blocked-save tests rely on. Its wait ends on `release()`.
/// A call on the main thread, where nothing could release it, does not
/// wait, and the watchdog ends a wait nobody released; both set `gaveUp`.
final class BlockingKeychainTests: XCTestCase {
    func testAWaitEndsOnRelease() async throws {
        let keychain = BlockingKeychain()
        let saving = Task.detached { try keychain.set(service: "s", account: "a", value: "pw") }
        await fulfillment(of: [keychain.entered], timeout: 5)

        XCTAssertTrue(keychain.isWaiting)
        XCTAssertNil(try keychain.get(service: "s", account: "a"))
        keychain.release()
        try await saving.value

        XCTAssertFalse(keychain.isWaiting)
        XCTAssertFalse(keychain.gaveUp)
        XCTAssertFalse(keychain.calledOnMainThread)
        XCTAssertEqual(try keychain.get(service: "s", account: "a"), "pw")
    }

    /// The watchdog is short here only so that a fake that did wait on
    /// the main thread fails this test at once instead of after it.
    @MainActor
    func testACallOnTheMainThreadDoesNotWait() throws {
        let keychain = BlockingKeychain(blocking: .delete, watchdog: .milliseconds(1), items: ["s/a": "pw"])

        try keychain.delete(service: "s", account: "a")

        XCTAssertTrue(keychain.calledOnMainThread)
        XCTAssertTrue(keychain.gaveUp)
        XCTAssertFalse(keychain.isWaiting)
        XCTAssertNil(try keychain.get(service: "s", account: "a"))
    }

    func testTheWatchdogEndsAWaitNobodyReleased() async throws {
        let keychain = BlockingKeychain(watchdog: .milliseconds(50))

        try await Task.detached { try keychain.set(service: "s", account: "a", value: "pw") }.value

        XCTAssertTrue(keychain.gaveUp)
        XCTAssertFalse(keychain.calledOnMainThread)
    }
}

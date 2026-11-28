import Foundation
import Observation

/// UI state for the status item and its panel. The controller mutates it;
/// the views only read it. `phase` changes the status item's layout, so it
/// is set outside any animation, and the item changes width once per change.
@MainActor
@Observable
final class MenuBarModel {
    enum Phase: Equatable, Sendable {
        case idle
        /// A start was asked for and the manager has not yet confirmed a
        /// session (the recovery agent can take seconds to answer, or
        /// refuse). Shows the projected countdown (`pendingCountdown`) and
        /// nothing that acts on a session.
        case starting
        case running

        /// The countdown and the end control belong to a confirmed session
        /// only; a pending start must not draw them.
        var showsRunningControls: Bool { self == .running }
    }

    /// What the item reads while a start is pending and there is no
    /// projected countdown to show.
    static let startingText = "Starting\u{2026}"
    /// What the panel says after the manager refused a start. The full
    /// reason follows it in the panel's status lines.
    static let startFailedText = "Couldn\u{2019}t start the session"

    var phase: Phase = .idle
    /// Why the last start was refused; cleared by the next start and when
    /// the panel closes.
    var startError: String?
    /// The panel is open.
    var panelOpen = false
    /// Countdown text shown while the manager is still starting or
    /// extending the session.
    var pendingCountdown: String?
    /// The session a pending start will become; the controller ticks
    /// `pendingCountdown` off it at 1 Hz while the phase is `.starting`.
    var pendingProjection: StartProjection?

    /// Animation trigger: the mark bounces whenever this changes.
    var iconBounce: Int = 0

    /// The session a start pressed at some moment will become, reduced to
    /// what the countdown needs: the same deadline and the same shape the
    /// manager will use, so the live text replaces the projection without a
    /// jump.
    struct StartProjection: Equatable, Sendable {
        let endsAt: Date
        let shape: CountdownShape

        /// What the countdown reads at `now`.
        func countdown(at now: Date) -> String {
            SessionMath.formatCountdown(remaining: SessionMath.remaining(until: endsAt, at: now), shape: shape)
        }
    }

    /// Project a start pressed at `now`. Pure, so it can be checked without
    /// a manager.
    static func projectedStart(now: Date, duration: TimeInterval, maxDuration: TimeInterval) -> StartProjection {
        let session = SessionMath.newSession(now: now, duration: duration, maxDuration: maxDuration)
        return StartProjection(endsAt: session.endsAt, shape: session.countdownShape)
    }

    /// The countdown a start pressed at `now` reads at that moment.
    static func projectedStartCountdown(now: Date, duration: TimeInterval, maxDuration: TimeInterval) -> String {
        projectedStart(now: now, duration: duration, maxDuration: maxDuration).countdown(at: now)
    }
}

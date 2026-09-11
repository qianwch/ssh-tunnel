import Foundation

/// Classifies the failure reason from the stderr tail after ssh exits
enum FailureKind: Equatable {
    case authFailed      // Authentication failed: stop reconnecting to avoid triggering server-side fail2ban
    case portInUse       // Local port in use / forwarding setup failed: stop reconnecting
    case hostKeyChanged  // Remote host key changed: stop reconnecting and prompt the user to handle it
    case transient       // Everything else is a transient failure: reconnect with backoff
    case launchFailed    // Process launch failed (e.g. ssh binary missing): stop reconnecting (design doc §9)
}

enum StderrClassifier {
    static func classify(_ tail: String) -> FailureKind {
        // Fast-fail signatures take priority over transient noise; hostKeyChanged has the highest priority
        if tail.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return .hostKeyChanged
        }
        if tail.contains("Permission denied") || tail.contains("Too many authentication failures") {
            return .authFailed
        }
        if tail.contains("Address already in use") {
            return .portInUse
        }
        return .transient
    }
}

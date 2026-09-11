import Foundation

enum Askpass {
    /// Handles the case where ssh calls back into this binary via SSH_ASKPASS. Returns true if handled (caller should exit).
    /// env/args/secretLookup are injectable for testing; when secretLookup is nil, the Keychain is read.
    static func runIfNeeded(
        env: [String: String] = ProcessInfo.processInfo.environment,
        args: [String] = CommandLine.arguments,
        secretLookup: ((UUID) -> String?)? = nil
    ) -> Bool {
        guard let idStr = env["SSHTUNNEL_ASKPASS_ID"],
              let id = UUID(uuidString: idStr) else { return false }
        let prompt = args.dropFirst().first ?? ""
        // A yes/no confirmation should never appear under accept-new; handled defensively
        if prompt.localizedCaseInsensitiveContains("yes/no") { print("yes"); return true }
        // Note: try? flattens the Optional, String?? -> String?
        let lookup = secretLookup ?? { try? KeychainStore().get(id: $0) }
        if let secret = lookup(id) {
            print(secret)
            return true
        }
        return true // Exit even if no password was found, so ssh fails authentication instead of hanging
    }
}

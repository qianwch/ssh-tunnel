import Foundation

/// Localization helper: resolves strings from the SPM resource bundle (Bundle.module).
/// All user-visible text goes through here to guarantee en / zh-Hans coverage.
func L(_ key: String) -> String {
    Bundle.module.localizedString(forKey: key, value: key, table: nil)
}

/// Variant with format arguments (e.g. "state.reconnecting" = "Reconnecting (attempt %d)")
func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), arguments: args)
}

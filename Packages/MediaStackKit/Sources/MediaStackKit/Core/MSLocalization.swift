import Foundation

/// Minimal runtime localization for domain messages produced outside the UI
/// layer. The app sets `isEnglish` from its own language switch; tests keep the
/// default Russian messages.
public enum MSLocalization {
    nonisolated(unsafe) public static var isEnglish = false

    public static func text(_ russian: String, _ english: String) -> String {
        isEnglish ? english : russian
    }
}

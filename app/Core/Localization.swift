import Foundation

/// Looks a message up in the string catalog. The English text is the key, so a
/// message without a translation still reads correctly.
func localized(_ text: String) -> String {
    NSLocalizedString(text, comment: "")
}

/// The same for a message with arguments: the key carries the format specifiers
/// (`%lld` for an Int, `%@` for a String).
func localized(_ format: String, _ arguments: CVarArg...) -> String {
    String(format: NSLocalizedString(format, comment: ""), arguments: arguments)
}

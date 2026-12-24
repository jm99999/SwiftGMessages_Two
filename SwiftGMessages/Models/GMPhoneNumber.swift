import Foundation

nonisolated enum GMPhoneNumber {
    /// The number to give the phone for what the user typed, or nil if that can't be a number.
    static func sendable(_ text: String) -> String? {
        let allowed = CharacterSet.decimalDigits.union(.whitespaces).union(CharacterSet(charactersIn: "+-().\u{2010}\u{2011}\u{2013}\u{202A}\u{202C}\u{00A0}"))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let number = normalize(trimmed)
        // The shortest are three-digit service numbers; the longest international numbers have 15.
        let digits = number.filter(\.isNumber).count
        return (3...15).contains(digits) ? number : nil
    }

    /// Removes the formatting, and adds the country code to a US number without one.
    static func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = String(String.UnicodeScalarView(
            trimmed.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
        ))
        if trimmed.hasPrefix("+") { return "+" + digits }
        if digits.count == 10 { return "+1" + digits }
        if digits.count == 11, digits.hasPrefix("1") { return "+" + digits }
        return digits
    }
}

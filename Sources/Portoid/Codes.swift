import Foundation

/// Finds one-time codes ("Your verification code is 482913", "G-482913 is your Google code").
enum OneTimeCode {
    private static let keywords = try! NSRegularExpression(pattern:
        #"\b(code|codes|verification|verify|otp|passcode|pass code|pin|one[- ]time|2fa|two[- ]factor|security|login|log in|sign[- ]in|authenticat\w*|confirm\w*|token)\b"#,
        options: [.caseInsensitive])
    // 4–8 digits (optionally split by a space or dash in the middle, like 123-456), or a
    // G-123456 style code. Not part of a longer number, a price, a time or a percentage.
    private static let candidate = try! NSRegularExpression(pattern:
        #"(?<![\d$€£.,:/#-])(?:[A-Z]{1,3}-)?(\d{3,4}[ -]\d{3,4}|\d{4,8})(?![\d%,:/]|\.\d|\s?(?:am|pm|AM|PM)\b)"#)

    static func find(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard keywords.firstMatch(in: text, range: range) != nil else { return nil }
        for m in candidate.matches(in: text, range: range) {
            guard let r = Range(m.range(at: 1), in: text) else { continue }
            let digits = text[r].filter(\.isNumber)
            guard (4...8).contains(digits.count) else { continue }
            // A year reads like a code: take 19xx/20xx only right after "code is", "PIN:" etc.
            if digits.count == 4, let y = Int(digits), (1900...2099).contains(y) {
                let before = text[..<r.lowerBound].suffix(12).lowercased()
                if !["code", "pin", "otp", " is ", ":"].contains(where: { before.contains($0) }) { continue }
            }
            return String(digits)
        }
        return nil
    }
}

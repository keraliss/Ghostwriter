import Foundation

/// Local heuristic filter that suppresses suspicious secrets, tokens, OTP codes,
/// and payment identifiers before text ever reaches the inference engine.
/// Treated as a defense-in-depth layer alongside OS/AX field safety checks.
public enum SafetyFilter {

    public enum SuppressionReason: String, Sendable, Equatable {
        case apiKeyOrToken
        case jwtToken
        case otpOrVerificationCode
        case paymentCardNumber
        case secretAssignment
        case highEntropySecret
    }

    public static func inspect(_ text: String) -> SuppressionReason? {
        guard !text.isEmpty else { return nil }

        // 1. Known API key / token prefixes.
        let keyPrefixes = [
            "sk-", "sk_live_", "sk_test_", "pk_live_", "pk_test_",
            "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
            "AIza", "AKIA", "ASIA", "xoxb-", "xoxp-", "xoxa-",
            "glpat-", "npm_", "pypi-", "Bearer ", "Basic "
        ]
        for prefix in keyPrefixes {
            if text.contains(prefix) {
                return .apiKeyOrToken
            }
        }

        // 2. JWT structure (eyJ... . eyJ... . ...).
        if text.contains("eyJ") {
            let parts = text.split(whereSeparator: { $0.isWhitespace })
            for token in parts where token.hasPrefix("eyJ") {
                if token.split(separator: ".").count >= 2 && token.count >= 24 {
                    return .jwtToken
                }
            }
        }

        // 3. Explicit credential/secret assignment patterns.
        let lowered = text.lowercased()
        let secretMarkers = [
            "password:", "password=", "passwd:", "passwd=",
            "passcode:", "passcode=", "api_key=", "apikey=",
            "api-key:", "secret=", "secret:", "client_secret",
            "private_key", "-----begin "
        ]
        for marker in secretMarkers {
            if lowered.contains(marker) {
                return .secretAssignment
            }
        }

        // 4. OTP / verification code near keywords or standalone 6-8 digit numeric suffix.
        let otpKeywords = ["otp", "code", "pin", "2fa", "mfa", "verification", "passcode", "token"]
        let hasOTPKeyword = otpKeywords.contains { lowered.contains($0) }
        let tokens = text.split(whereSeparator: { $0.isWhitespace || $0 == ":" || $0 == "=" || $0 == "," })
        for rawToken in tokens {
            let digitsOnly = rawToken.filter { $0.isASCII && $0.isNumber }
            let clean = rawToken.filter { $0 != "-" && $0 != " " }
            if hasOTPKeyword && digitsOnly.count >= 4 && digitsOnly.count <= 8 && digitsOnly.count == clean.count {
                return .otpOrVerificationCode
            }
            // Standalone 6-digit code at end of text.
            if rawToken == tokens.last && digitsOnly.count == 6 && digitsOnly.count == clean.count {
                return .otpOrVerificationCode
            }
        }

        // 5. Credit / payment card number (13-19 digits passing Luhn check).
        if containsLuhnCardNumber(text) {
            return .paymentCardNumber
        }

        // 6. High-entropy opaque token (>= 24 alphanumeric/base64url chars with mixed classes).
        for rawToken in tokens {
            if rawToken.count >= 24 && isLikelyOpaqueToken(String(rawToken)) {
                return .highEntropySecret
            }
        }

        return nil
    }

    public static func isSafeForInference(_ text: String) -> Bool {
        inspect(text) == nil
    }

    private static func containsLuhnCardNumber(_ text: String) -> Bool {
        var digitRun: [Int] = []
        var nonDigitSeparators = 0
        for ch in text {
            if let d = ch.wholeNumberValue, ch.isASCII {
                digitRun.append(d)
                nonDigitSeparators = 0
            } else if (ch == " " || ch == "-") && !digitRun.isEmpty && nonDigitSeparators == 0 {
                nonDigitSeparators += 1
            } else {
                if digitRun.count >= 13 && digitRun.count <= 19 && passesLuhn(digitRun) {
                    return true
                }
                digitRun.removeAll(keepingCapacity: true)
                nonDigitSeparators = 0
            }
        }
        return digitRun.count >= 13 && digitRun.count <= 19 && passesLuhn(digitRun)
    }

    private static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        let parity = digits.count % 2
        for (i, digit) in digits.enumerated() {
            var val = digit
            if i % 2 == parity {
                val *= 2
                if val > 9 { val -= 9 }
            }
            sum += val
        }
        return sum % 10 == 0
    }

    private static func isLikelyOpaqueToken(_ token: String) -> Bool {
        guard token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" || $0 == "/" || $0 == "=") }) else {
            return false
        }
        let hasUpper = token.contains { $0.isUppercase }
        let hasLower = token.contains { $0.isLowercase }
        let hasDigit = token.contains { $0.isNumber }
        let classes = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0)
        if classes < 2 { return false }
        // Check character diversity (Shannon entropy proxy).
        let uniqueCount = Set(token).count
        return Double(uniqueCount) / Double(token.count) >= 0.45 && (hasDigit && (hasUpper || hasLower))
    }
}

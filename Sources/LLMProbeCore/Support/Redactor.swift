import Foundation

/// Secret-safe rendering. Everything user visible goes through here so keys can
/// never leak into logs, screenshots or exported reports.
public enum Redactor {
    /// Keep a short prefix and suffix so a user can tell two keys apart.
    public static func mask(_ secret: String, keepPrefix: Int = 4, keepSuffix: Int = 4) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        if trimmed.count <= keepPrefix + keepSuffix + 4 {
            return String(repeating: "•", count: max(4, min(8, trimmed.count)))
        }
        let prefix = trimmed.prefix(keepPrefix)
        let suffix = trimmed.suffix(keepSuffix)
        return "\(prefix)…\(suffix)"
    }

    /// Masks anything that looks like a credential in free text.
    public static func scrub(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        // More specific prefixes (`sk-ant-`) must precede generic `sk-`.
        let patterns: [(String, String)] = [
            (#"(sk-ant-[A-Za-z0-9_\-]{6,})"#, "sk-ant-…"),
            (#"(sk-[A-Za-z0-9_\-]{6,})"#, "sk-…"),
            (#"(gho_[A-Za-z0-9]{10,})"#, "gho_…"),
            (#"(ghp_[A-Za-z0-9]{10,})"#, "ghp_…"),
            (#"(github_pat_[A-Za-z0-9_]{12,})"#, "github_pat_…"),
            (#"(xox[baprs]-[A-Za-z0-9\-]{10,})"#, "xox…"),
            (#"(user_[A-Za-z0-9]{16,})"#, "user_…"),
            (#"(ms-[a-f0-9\-]{16,})"#, "ms-…"),
            (#"(AIza[0-9A-Za-z_\-]{20,})"#, "AIza…"),
            (#"(AKIA[0-9A-Z]{16})"#, "AKIA…"),
            (#"(ya29\.[A-Za-z0-9_\-\.]{10,})"#, "ya29.…"),
            (#"(1//[A-Za-z0-9_\-\.]{10,})"#, "1//…"),
            // Double-quoted JSON / TOML / code assignments
            (#"("?(?:api[_-]?key|apikey|auth[_-]?token|access[_-]?token|secret|password|authorization|x-api-key|x-goog-api-key|proxy-authorization)"?\s*[:=]\s*")([^"]{6,})""#, "$1•••\""),
            // Single-quoted assignments
            (#"('?(?:api[_-]?key|apikey|auth[_-]?token|access[_-]?token|secret|password|authorization|x-api-key|x-goog-api-key|proxy-authorization)'?\s*[:=]\s*')([^']{6,})'"#, "$1•••'"),
            // Unquoted assignments / header lines (`api_key=abc123...` or `x-api-key: abc123...`)
            (#"(\b(?:api[_-]?key|apikey|auth[_-]?token|access[_-]?token|secret|password|x-api-key|x-goog-api-key|proxy-authorization)\s*[:=]\s*)([A-Za-z0-9_\-\.\+\/=]{6,})"#, "$1•••"),
            // Bearer / Basic tokens
            (#"(\b(?:Bearer|Basic)\s+)([A-Za-z0-9_\-\.\+\/=]{8,})"#, "$1•••"),
            // URL query parameter credentials
            (#"([?&](?:key|api_key|apikey|token|access_token|secret)=)([^&\s"']+)"#, "$1•••"),
            // URL userinfo (`https://user:pass@host`)
            (#"(https?://)([^:/@\s]+):([^@/\s]+)@"#, "$1$2:•••@"),
        ]
        for (pattern, replacement) in patterns {
            result = replace(pattern: pattern, in: result, with: replacement)
        }
        return result
    }

    /// Replaces known secrets verbatim (longest first), then applies the generic patterns.
    public static func scrub(_ text: String, knownSecrets: [String]) -> String {
        var result = text
        var seen = Set<String>()
        let ordered = knownSecrets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 4 && seen.insert($0).inserted }
            .sorted { $0.count > $1.count }
        for secret in ordered {
            let replacement = secret.count >= 12 ? mask(secret) : "•••"
            result = result.replacingOccurrences(of: secret, with: replacement)
        }
        return scrub(result)
    }

    /// Scrubs sensitive query parameters and userinfo from URLs for display/logging.
    public static func scrubURL(_ url: String, knownSecrets: [String] = []) -> String {
        scrub(url, knownSecrets: knownSecrets)
    }

    /// Header dictionary safe for display: auth-shaped headers are masked.
    public static func safeHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            let lowered = key.lowercased()
            if lowered == "authorization" || lowered == "proxy-authorization"
                || lowered == "x-api-key" || lowered == "x-goog-api-key"
                || lowered == "cookie" || lowered == "set-cookie"
                || lowered.contains("token") || lowered.contains("secret")
                || lowered.contains("key") || lowered.contains("auth") {
                result[key] = mask(value)
            } else {
                result[key] = scrub(value)
            }
        }
        return result
    }

    private static func replace(pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

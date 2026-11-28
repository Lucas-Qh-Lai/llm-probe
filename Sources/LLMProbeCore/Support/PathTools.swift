import Foundation

/// Path helpers shared by discovery, storage and the CLI.
public enum PathTools {
    public static var homeDirectory: String {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty { return home }
        return NSHomeDirectory()
    }

    /// Expands a leading `~` and any environment variable form `$VAR` or `${VAR}` in a single pass.
    public static func expand(_ path: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? homeDirectory
        var value = path
        if value == "~" {
            value = home
        } else if value.hasPrefix("~/") {
            value = home + String(value.dropFirst(1))
        } else if value.hasPrefix("~") {
            value = (value as NSString).expandingTildeInPath
        }
        guard value.contains("$"),
              let regex = try? NSRegularExpression(pattern: #"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))"#) else {
            return value
        }
        let ns = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return value }
        var out = ""
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let braceRange = match.range(at: 1)
            let bareRange = match.range(at: 2)
            let keyRange = braceRange.location != NSNotFound ? braceRange : bareRange
            let key = ns.substring(with: keyRange)
            if let replacement = environment[key] {
                out += replacement
            } else {
                out += ns.substring(with: range)
            }
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    /// `~/Library/...` style short form, for display only.
    public static func abbreviate(_ path: String) -> String {
        let home = homeDirectory
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    public static func appSupportDirectory(appName: String = "LLMProbe") -> URL {
        let base: URL
        #if os(macOS)
        base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: homeDirectory).appendingPathComponent("Library/Application Support")
        #else
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg)
        } else {
            base = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".config")
        }
        #endif
        return base.appendingPathComponent(appName, isDirectory: true)
    }

    /// True when the regular file exists and is readable (directories return false).
    public static func isReadableFile(_ path: String) -> Bool {
        let expanded = expand(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isReadableFile(atPath: expanded)
    }

    public static func readText(_ path: String) -> String? {
        let expanded = expand(path)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: expanded)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func readJSON(_ path: String) -> Any? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: expand(path))) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    public static func relativeToHome(_ path: String) -> String {
        abbreviate(expand(path))
    }
}

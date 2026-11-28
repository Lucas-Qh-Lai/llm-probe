import Foundation

/// A small TOML reader for the subset used by agent configuration files:
/// tables, arrays of tables (`[[...]]`), dotted keys, strings (including
/// multiline), numbers (with underscores), booleans, arrays and inline tables.
///
/// It exists so the app can read `~/.codex/config.toml` without pulling a
/// dependency into a tool whose whole point is to stay auditable and local.
public enum MiniTOML {
    public static func parse(_ text: String) -> [String: Any] {
        parseStrict(text) ?? [:]
    }

    public static func parseStrict(_ text: String) -> [String: Any]? {
        var root: [String: Any] = [:]
        var currentPath: [String] = []
        var sawFatalSyntaxError = false

        let logicalLines = collectLogicalLines(text)
        for rawLine in logicalLines {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("[[") && line.hasSuffix("]]") {
                let path = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                let split = splitPath(path)
                guard !split.isEmpty else { sawFatalSyntaxError = true; continue }
                currentPath = split
                appendTable(at: currentPath, root: &root)
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let path = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                let split = splitPath(path)
                guard !split.isEmpty else { sawFatalSyntaxError = true; continue }
                currentPath = split
                ensureTable(at: currentPath, in: &root)
                continue
            }
            guard let equals = indexOfTopLevelEquals(line) else {
                sawFatalSyntaxError = true
                continue
            }
            let keyPart = String(line[line.startIndex..<equals]).trimmingCharacters(in: .whitespaces)
            let valuePart = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyPart.isEmpty else { sawFatalSyntaxError = true; continue }
            let keyPath = currentPath + splitPath(keyPart, allowDots: true)
            let value = parseValue(valuePart)
            set(value, at: keyPath, in: &root)
        }

        if root.isEmpty && sawFatalSyntaxError {
            return nil
        }
        return root
    }

    /// Joins physical lines when a multiline string (`"""`/`'''`) or a multiline
    /// array/inline table (`[` / `{`) spans across line breaks.
    private static func collectLogicalLines(_ text: String) -> [String] {
        var logical: [String] = []
        var buffer = ""
        var bracketDepth = 0
        var multilineDelimiter: String? // "\"\"\"" or "'''"

        for rawLine in text.components(separatedBy: .newlines) {
            if let delim = multilineDelimiter {
                buffer += "\n" + rawLine
                if closesMultilineString(rawLine, delimiter: delim) {
                    multilineDelimiter = nil
                    if bracketDepth == 0 {
                        logical.append(buffer)
                        buffer = ""
                    }
                }
                continue
            }

            if buffer.isEmpty {
                buffer = rawLine
            } else {
                buffer += "\n" + rawLine
            }

            let state = scanLineState(rawLine)
            bracketDepth = max(0, bracketDepth + state.bracketDelta)
            if let opened = state.openedMultilineDelimiter {
                multilineDelimiter = opened
                continue
            }
            if bracketDepth == 0 {
                logical.append(buffer)
                buffer = ""
            }
        }
        if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            logical.append(buffer)
        }
        return logical
    }

    private static func closesMultilineString(_ line: String, delimiter: String) -> Bool {
        if delimiter == "\"\"\"" {
            var escaped = false
            var consecutive = 0
            for ch in line {
                if escaped { escaped = false; consecutive = 0; continue }
                if ch == "\\" { escaped = true; consecutive = 0; continue }
                if ch == "\"" {
                    consecutive += 1
                    if consecutive >= 3 { return true }
                } else {
                    consecutive = 0
                }
            }
            return false
        } else {
            return line.contains("'''")
        }
    }

    private static func scanLineState(_ line: String) -> (bracketDelta: Int, openedMultilineDelimiter: String?) {
        let chars = Array(line)
        var i = 0
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var delta = 0

        while i < chars.count {
            let ch = chars[i]
            if inBasic {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasic = false
                }
                i += 1
                continue
            }
            if inLiteral {
                if ch == "'" { inLiteral = false }
                i += 1
                continue
            }
            if ch == "#" { break }
            if ch == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                // Check whether it closes on this same line.
                let rest = String(chars[(i + 3)...])
                if let closeRange = rest.range(of: "\"\"\"") {
                    let advance = 3 + rest.distance(from: rest.startIndex, to: closeRange.upperBound)
                    i += advance
                    continue
                }
                return (delta, "\"\"\"")
            }
            if ch == "'", i + 2 < chars.count, chars[i + 1] == "'", chars[i + 2] == "'" {
                let rest = String(chars[(i + 3)...])
                if let closeRange = rest.range(of: "'''") {
                    let advance = 3 + rest.distance(from: rest.startIndex, to: closeRange.upperBound)
                    i += advance
                    continue
                }
                return (delta, "'''")
            }
            if ch == "\"" { inBasic = true }
            else if ch == "'" { inLiteral = true }
            else if ch == "[" || ch == "{" { delta += 1 }
            else if ch == "]" || ch == "}" { delta -= 1 }
            i += 1
        }
        return (delta, nil)
    }

    // MARK: - Value parsing

    static func parseValue(_ raw: String) -> Any {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        if value.hasPrefix("\"\"\"") {
            return parseMultilineBasicString(value)
        }
        if value.hasPrefix("'''") {
            return parseMultilineLiteralString(value)
        }
        if value.hasPrefix("\"") { return parseBasicString(value) }
        if value.hasPrefix("'") { return parseLiteralString(value) }
        if value.hasPrefix("[") { return parseArray(value) }
        if value.hasPrefix("{") { return parseInlineTable(value) }
        if value == "true" { return true }
        if value == "false" { return false }
        let numeric = value.replacingOccurrences(of: "_", with: "")
        if isTOMLInteger(numeric), let intValue = Int(numeric) { return intValue }
        if isTOMLFloat(numeric), let doubleValue = Double(numeric) { return doubleValue }
        return value
    }

    private static func isTOMLInteger(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let body = (s.hasPrefix("+") || s.hasPrefix("-")) ? String(s.dropFirst()) : s
        return !body.isEmpty && body.allSatisfy(\.isNumber)
    }

    private static func isTOMLFloat(_ s: String) -> Bool {
        guard s.contains(".") || s.contains("e") || s.contains("E") else { return false }
        return Double(s) != nil
    }

    private static func parseMultilineBasicString(_ value: String) -> String {
        var body = String(value.dropFirst(3))
        if body.hasPrefix("\r\n") { body.removeFirst(2) }
        else if body.hasPrefix("\n") { body.removeFirst() }
        if let end = body.range(of: "\"\"\"", options: .backwards) {
            body = String(body[..<end.lowerBound])
        }
        return unescapeBasic(body)
    }

    private static func parseMultilineLiteralString(_ value: String) -> String {
        var body = String(value.dropFirst(3))
        if body.hasPrefix("\r\n") { body.removeFirst(2) }
        else if body.hasPrefix("\n") { body.removeFirst() }
        if let end = body.range(of: "'''", options: .backwards) {
            body = String(body[..<end.lowerBound])
        }
        return body
    }

    private static func parseBasicString(_ value: String) -> String {
        var raw = ""
        var iterator = value.dropFirst().makeIterator()
        var escaped = false
        while let character = iterator.next() {
            if escaped {
                raw.append("\\")
                raw.append(character)
                escaped = false
                continue
            }
            if character == "\\" { escaped = true; continue }
            if character == "\"" { break }
            raw.append(character)
        }
        return unescapeBasic(raw)
    }

    private static func unescapeBasic(_ raw: String) -> String {
        var result = ""
        var escaped = false
        for character in raw {
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "r": result.append("\r")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                default: result.append(character)
                }
                escaped = false
                continue
            }
            if character == "\\" { escaped = true; continue }
            result.append(character)
        }
        return result
    }

    private static func parseLiteralString(_ value: String) -> String {
        var result = ""
        var seenOpening = false
        for character in value {
            if !seenOpening {
                seenOpening = true
                continue
            }
            if character == "'" { break }
            result.append(character)
        }
        return result
    }

    private static func parseArray(_ value: String) -> [Any] {
        guard value.hasPrefix("["), value.hasSuffix("]") else { return [] }
        let inner = String(value.dropFirst().dropLast())
        return splitTopLevel(inner, separator: ",")
            .map { stripComment($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { parseValue($0) }
    }

    private static func parseInlineTable(_ value: String) -> [String: Any] {
        guard value.hasPrefix("{"), value.hasSuffix("}") else { return [:] }
        let inner = String(value.dropFirst().dropLast())
        var table: [String: Any] = [:]
        for pair in splitTopLevel(inner, separator: ",") {
            guard let equals = indexOfTopLevelEquals(pair) else { continue }
            let key = String(pair[pair.startIndex..<equals]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawValue = String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let path = splitPath(key, allowDots: true)
            set(parseValue(rawValue), at: path, in: &table)
        }
        return table
    }

    // MARK: - Helpers

    static func stripComment(_ line: String) -> String {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var result = ""
        for character in line {
            if inBasic {
                result.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inBasic = false
                }
                continue
            }
            if inLiteral {
                result.append(character)
                if character == "'" { inLiteral = false }
                continue
            }
            if character == "\"" { inBasic = true; result.append(character); continue }
            if character == "'" { inLiteral = true; result.append(character); continue }
            if character == "#" { break }
            result.append(character)
        }
        return result
    }

    static func indexOfTopLevelEquals(_ line: String) -> String.Index? {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var depth = 0
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if inBasic {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inBasic = false
                }
            } else if inLiteral {
                if character == "'" { inLiteral = false }
            } else {
                if character == "\"" { inBasic = true }
                else if character == "'" { inLiteral = true }
                else if character == "[" || character == "{" { depth += 1 }
                else if character == "]" || character == "}" { depth = max(0, depth - 1) }
                else if character == "=" && depth == 0 { return index }
            }
            index = line.index(after: index)
        }
        return nil
    }

    static func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var depth = 0
        for character in text {
            if inBasic {
                current.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inBasic = false
                }
                continue
            }
            if inLiteral {
                current.append(character)
                if character == "'" { inLiteral = false }
                continue
            }
            if character == "\"" { inBasic = true }
            else if character == "'" { inLiteral = true }
            else if character == "[" || character == "{" { depth += 1 }
            else if character == "]" || character == "}" { depth = max(0, depth - 1) }
            else if character == separator && depth == 0 {
                parts.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(current) }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func splitPath(_ path: String, allowDots: Bool = true) -> [String] {
        guard allowDots else { return [path] }
        return splitTopLevel(path, separator: ".").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }.filter { !$0.isEmpty }
    }

    // MARK: - Mutation

    static func ensureTable(at path: [String], in root: inout [String: Any]) {
        guard !path.isEmpty else { return }
        setTable(path: path, root: &root)
    }

    private static func setTable(path: [String], root: inout [String: Any]) {
        guard let first = path.first else { return }
        if path.count == 1 {
            if root[first] as? [String: Any] == nil && root[first] as? [[String: Any]] == nil {
                root[first] = [String: Any]()
            }
            return
        }
        if var list = root[first] as? [[String: Any]], !list.isEmpty {
            var last = list.removeLast()
            setTable(path: Array(path.dropFirst()), root: &last)
            list.append(last)
            root[first] = list
            return
        }
        var child = (root[first] as? [String: Any]) ?? [String: Any]()
        setTable(path: Array(path.dropFirst()), root: &child)
        root[first] = child
    }

    private static func appendTable(at path: [String], root: inout [String: Any]) {
        guard let first = path.first else { return }
        if path.count == 1 {
            var list = (root[first] as? [[String: Any]]) ?? []
            list.append([String: Any]())
            root[first] = list
            return
        }
        if var list = root[first] as? [[String: Any]], !list.isEmpty {
            var last = list.removeLast()
            appendTable(at: Array(path.dropFirst()), root: &last)
            list.append(last)
            root[first] = list
            return
        }
        var child = (root[first] as? [String: Any]) ?? [String: Any]()
        appendTable(at: Array(path.dropFirst()), root: &child)
        root[first] = child
    }

    static func set(_ value: Any, at path: [String], in root: inout [String: Any]) {
        guard let first = path.first else { return }
        if path.count == 1 {
            root[first] = value
            return
        }
        if var list = root[first] as? [[String: Any]], !list.isEmpty {
            var last = list.removeLast()
            set(value, at: Array(path.dropFirst()), root: &last)
            list.append(last)
            root[first] = list
            return
        }
        var child = (root[first] as? [String: Any]) ?? [String: Any]()
        set(value, at: Array(path.dropFirst()), in: &child)
        root[first] = child
    }

    private static func set(_ value: Any, at path: [String], root: inout [String: Any]) {
        set(value, at: path, in: &root)
    }
}

// MARK: - Typed lookups

public extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? {
        switch self[key] {
        case let value as String: return value
        case let value as Int: return "\(value)"
        case let value as Double: return "\(value)"
        case let value as Bool: return value ? "true" : "false"
        default: return nil
        }
    }

    func int(_ key: String) -> Int? {
        switch self[key] {
        case let value as Int: return value
        case let value as Double: return Int(value)
        case let value as String: return Int(value)
        default: return nil
        }
    }

    func bool(_ key: String) -> Bool? {
        switch self[key] {
        case let value as Bool: return value
        case let value as String: return ["true", "1", "yes"].contains(value.lowercased())
        case let value as Int: return value != 0
        default: return nil
        }
    }

    func table(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }

    func stringMap(_ key: String) -> [String: String] {
        guard let raw = self[key] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in raw {
            if let text = value as? String { result[key] = text }
        }
        return result
    }
}

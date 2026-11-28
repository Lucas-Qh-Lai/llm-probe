import Foundation

public struct SSEEvent: Sendable, Equatable {
    public var event: String?
    public var data: String
    public var id: String?
    public var retry: Int?

    public var isDone: Bool {
        data.trimmingCharacters(in: .whitespaces) == "[DONE]"
    }
}

/// Incremental Server-Sent Events decoder.
///
/// Frames, multi-byte UTF-8 sequences and CRLF pairs can all be split across
/// TCP packets, so the decoder buffers trailing incomplete UTF-8 bytes and
/// pending `\r` characters and only emits complete events (terminated by a
/// blank line).
public struct SSEDecoder: Sendable {
    private var pendingBytes = Data()
    private var buffer = ""
    private var trailingCR = false
    private var pendingEvent: String?
    private var pendingData: [String] = []
    private var pendingID: String?
    private var pendingRetry: Int?

    public init() {}

    public mutating func ingest(_ data: Data) -> [SSEEvent] {
        guard !data.isEmpty else { return [] }
        pendingBytes.append(data)
        let text = decodeCompleteUTF8Prefix()
        guard !text.isEmpty else { return [] }
        return appendDecodedText(text)
    }

    public mutating func flush() -> [SSEEvent] {
        var events: [SSEEvent] = []
        if !pendingBytes.isEmpty {
            let tail = String(decoding: pendingBytes, as: UTF8.self)
            pendingBytes.removeAll(keepingCapacity: false)
            if !tail.isEmpty {
                events.append(contentsOf: appendDecodedText(tail))
            }
        }
        if trailingCR {
            trailingCR = false
            events.append(contentsOf: processNewlineBoundary())
        }
        if !buffer.isEmpty {
            if let event = consume(line: buffer) { events.append(event) }
            buffer = ""
        }
        if let event = emitPending() { events.append(event) }
        return events
    }

    private mutating func appendDecodedText(_ rawText: String) -> [SSEEvent] {
        var text = rawText
        if trailingCR {
            trailingCR = false
            if text.hasPrefix("\n") {
                text.removeFirst()
            }
            // The previous chunk ended with `\r`, which always terminates the line.
            var events = processNewlineBoundary()
            events.append(contentsOf: appendNormalisedText(text))
            return events
        }
        return appendNormalisedText(text)
    }

    private mutating func appendNormalisedText(_ text: String) -> [SSEEvent] {
        guard !text.isEmpty else { return [] }
        var normalised = text
        if normalised.hasSuffix("\r") {
            trailingCR = true
            normalised.removeLast()
        }
        normalised = normalised
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        buffer += normalised
        return drainCompleteLines()
    }

    private mutating func processNewlineBoundary() -> [SSEEvent] {
        let line = buffer
        buffer = ""
        if let event = consume(line: line) { return [event] }
        return []
    }

    private mutating func drainCompleteLines() -> [SSEEvent] {
        var events: [SSEEvent] = []
        while let newlineIndex = buffer.firstIndex(of: "\n") {
            let line = String(buffer[buffer.startIndex..<newlineIndex])
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if let event = consume(line: line) { events.append(event) }
        }
        return events
    }

    /// Decodes the longest valid UTF-8 prefix from `pendingBytes`, leaving only
    /// a valid trailing partial UTF-8 sequence (1–3 bytes) for the next chunk.
    private mutating func decodeCompleteUTF8Prefix() -> String {
        if let whole = String(data: pendingBytes, encoding: .utf8) {
            pendingBytes.removeAll(keepingCapacity: true)
            return whole
        }
        let trailingIncomplete = Self.trailingIncompleteUTF8Length(pendingBytes)
        let splitIndex = pendingBytes.count - trailingIncomplete
        guard splitIndex > 0 else { return "" }
        let prefix = pendingBytes.prefix(splitIndex)
        pendingBytes = Data(pendingBytes.suffix(trailingIncomplete))
        return String(data: prefix, encoding: .utf8) ?? String(decoding: prefix, as: UTF8.self)
    }

    private static func trailingIncompleteUTF8Length(_ data: Data) -> Int {
        let count = data.count
        let maxTail = min(3, count)
        guard maxTail > 0 else { return 0 }
        for length in 1...maxTail {
            let byte = data[count - length]
            if (byte & 0x80) == 0 {
                // ASCII byte: nothing incomplete after it.
                return 0
            }
            if (byte & 0xC0) == 0xC0 {
                let expected: Int
                if (byte & 0xE0) == 0xC0 { expected = 2 }
                else if (byte & 0xF0) == 0xE0 { expected = 3 }
                else if (byte & 0xF8) == 0xF0 { expected = 4 }
                else { return 0 }
                return length < expected ? length : 0
            }
        }
        return 0
    }

    private mutating func consume(line: String) -> SSEEvent? {
        if line.isEmpty {
            return emitPending()
        }
        if line.hasPrefix(":") { return nil }
        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[line.startIndex..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event": pendingEvent = value
        case "data": pendingData.append(value)
        case "id": pendingID = value
        case "retry": pendingRetry = Int(value)
        default: break
        }
        return nil
    }

    private mutating func emitPending() -> SSEEvent? {
        guard !pendingData.isEmpty || pendingEvent != nil else { return nil }
        let event = SSEEvent(
            event: pendingEvent,
            data: pendingData.joined(separator: "\n"),
            id: pendingID,
            retry: pendingRetry
        )
        pendingEvent = nil
        pendingData = []
        pendingID = nil
        pendingRetry = nil
        return event
    }
}

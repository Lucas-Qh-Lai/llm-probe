import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Persistent state: saved endpoints, preferences and the capability cache.
public struct AppState: Codable, Sendable {
    public var version: Int
    public var endpoints: [ProbeEndpoint]
    public var selectedID: UUID?
    public var cache: CapabilityCache
    public var lastDiscovery: Date?
    /// Speed history keyed by `ProbeEndpoint.dedupeKey`.
    public var history: [String: [HistorySample]]
    /// Run the selected endpoint once when the app opens.
    public var autoRunOnLaunch: Bool

    public init(
        version: Int = 1,
        endpoints: [ProbeEndpoint] = [],
        selectedID: UUID? = nil,
        cache: CapabilityCache = CapabilityCache(),
        lastDiscovery: Date? = nil,
        history: [String: [HistorySample]] = [:],
        autoRunOnLaunch: Bool = false
    ) {
        self.version = version
        self.endpoints = endpoints
        self.selectedID = selectedID
        self.cache = cache
        self.lastDiscovery = lastDiscovery
        self.history = history
        self.autoRunOnLaunch = autoRunOnLaunch
    }
}

/// One point on the speed chart.
public struct HistorySample: Codable, Sendable, Identifiable {
    public var id: UUID
    public var date: Date
    public var timeToFirstTokenMS: Double?
    public var outputTokensPerSecond: Double?
    public var tokens: Int
    public var verdict: HealthVerdict

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        timeToFirstTokenMS: Double? = nil,
        outputTokensPerSecond: Double? = nil,
        tokens: Int = 0,
        verdict: HealthVerdict = .unknown
    ) {
        self.id = id
        self.date = date
        self.timeToFirstTokenMS = timeToFirstTokenMS
        self.outputTokensPerSecond = outputTokensPerSecond
        self.tokens = tokens
        self.verdict = verdict
    }
}

/// Capability answers remembered between runs.
///
/// This is what makes repeat runs nearly free: a model whose context window and
/// modalities are already known is not asked again.
public struct CapabilityCache: Codable, Sendable {
    public var entries: [String: [Capability: CapabilityFinding]]
    public var updatedAt: Date?

    public init(entries: [String: [Capability: CapabilityFinding]] = [:], updatedAt: Date? = nil) {
        self.entries = entries
        self.updatedAt = updatedAt
    }

    public static func key(for endpoint: ProbeEndpoint) -> String {
        endpoint.dedupeKey
    }

    private static func legacyKey(for endpoint: ProbeEndpoint) -> String {
        "\(endpoint.wireAPI.rawValue)|\(endpoint.baseURL.lowercased())|\(endpoint.model)"
    }

    public func findings(for endpoint: ProbeEndpoint) -> [Capability: CapabilityFinding] {
        if let exact = entries[Self.key(for: endpoint)] { return exact }
        return entries[Self.legacyKey(for: endpoint)] ?? [:]
    }

    public mutating func store(_ report: EndpointReport) {
        let key = Self.key(for: report.endpoint)
        var merged = entries[key] ?? entries[Self.legacyKey(for: report.endpoint)] ?? [:]
        for finding in report.capabilityEvidence {
            if let existing = merged[finding.capability] {
                // Live evidence beats metadata, which beats config/heuristics.
                let ranking: [EvidenceKind: Int] = [.liveProbe: 3, .metadata: 2, .config: 1, .heuristic: 0, .unknown: 0]
                let newRank = ranking[finding.evidence] ?? 0
                let oldRank = ranking[existing.evidence] ?? 0
                if newRank > oldRank {
                    merged[finding.capability] = finding
                } else if newRank == oldRank, !finding.isFromCache {
                    merged[finding.capability] = finding
                }
            } else {
                merged[finding.capability] = finding
            }
        }
        entries[key] = merged
        let legacy = Self.legacyKey(for: report.endpoint)
        if legacy != key { entries.removeValue(forKey: legacy) }
        updatedAt = Date()
    }
}

private extension CapabilityFinding {
    var isFromCache: Bool {
        detail?.hasSuffix(" (cached)") == true
    }
}

/// Reads and writes the app state file.
///
/// The file is created with `0600` permissions because it can contain inline
/// credentials discovered from other apps. Nothing is ever uploaded.
public enum EndpointStoreFile {
    public struct LoadResult: Sendable {
        public var state: AppState
        public var errorMessage: String?
        public var backupPath: String?
    }

    public static var directoryURL: URL {
        if let override = ProcessInfo.processInfo.environment["LLM_PROBE_HOME"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: PathTools.expand(override), isDirectory: true)
        }
        if let override = LaunchOptions.shared.stateDirectory,
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: PathTools.expand(override), isDirectory: true)
        }
        return PathTools.appSupportDirectory()
    }

    public static var stateURL: URL {
        directoryURL.appendingPathComponent("state.json")
    }

    public static func load() -> AppState {
        loadWithStatus().state
    }

    public static func loadWithStatus() -> LoadResult {
        let url = stateURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return LoadResult(state: AppState(), errorMessage: nil, backupPath: nil)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return LoadResult(
                state: AppState(),
                errorMessage: L10n.pick(zh: "无法读取状态文件：\(error.localizedDescription)", en: "Could not read state file: \(error.localizedDescription)"),
                backupPath: nil
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let state = try decoder.decode(AppState.self, from: data)
            return LoadResult(state: state, errorMessage: nil, backupPath: nil)
        } catch {
            let backupPath = backupCorruptFile(at: url, data: data)
            return LoadResult(
                state: AppState(),
                errorMessage: L10n.pick(
                    zh: "状态文件损坏，已备份至 \(backupPath.map(PathTools.abbreviate) ?? "原目录")。",
                    en: "State file was corrupt and has been backed up to \(backupPath.map(PathTools.abbreviate) ?? "the state folder")."
                ),
                backupPath: backupPath
            )
        }
    }

    private static func backupCorruptFile(at url: URL, data: Data) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupURL = url.deletingLastPathComponent().appendingPathComponent("state.corrupt-\(stamp).json")
        guard writeSecureFile(data: data, to: backupURL) else { return nil }
        return backupURL.path
    }

    @discardableResult
    public static func save(_ state: AppState) -> Bool {
        let directory = directoryURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return false }
        return writeSecureFile(data: data, to: stateURL)
    }

    private static func writeSecureFile(data: Data, to destination: URL) -> Bool {
        let dir = destination.deletingLastPathComponent()
        let tempName = ".state.\(UUID().uuidString).tmp"
        let tempURL = dir.appendingPathComponent(tempName)
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }

        var writeOK = true
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                #if canImport(Darwin)
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                #elseif canImport(Glibc)
                let written = Glibc.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                #else
                let written = -1
                #endif
                if written <= 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                }
                offset += written
            }
        }
        if writeOK { _ = fsync(fd) }
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd)
        #endif

        guard writeOK else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        // Guarantee 0600 regardless of umask before exposing via rename.
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        if rename(tempURL.path, destination.path) != 0 {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        return true
    }

    public static func reset() {
        try? FileManager.default.removeItem(at: stateURL)
    }
}

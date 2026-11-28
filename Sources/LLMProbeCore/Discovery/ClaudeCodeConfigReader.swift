import Foundation

/// Reads Claude Code configuration (`~/.claude/settings.json` and friends).
///
/// The env-block parser is shared with the CC Switch reader, which stores the
/// same `ANTHROPIC_*` block for every Claude-family provider it manages.
public enum ClaudeCodeConfigReader {
    private static let allEnvKeys = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_DEFAULT_FABLE_MODEL",
        "CLAUDE_CODE_SUBAGENT_MODEL",
    ]

    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let home = PathTools.homeDirectory
        let primary = home + "/.claude/settings.json"
        let identifier = "claude-code"
        let name = "Claude Code"
        let candidatePaths = [home + "/.claude.json", primary, home + "/.claude/settings.local.json"]

        var merged: [String: Any] = [:]
        var foundPaths: [String] = []
        var existingCount = 0
        for path in candidatePaths {
            guard PathTools.isReadableFile(path) else { continue }
            existingCount += 1
            guard let text = PathTools.readText(path),
                  let object = MiniJSONC.parse(text) else { continue }
            foundPaths.append(path)
            if let env = object["env"] as? [String: Any] {
                for (key, value) in env { merged[key] = value }
            }
            for key in allEnvKeys {
                if let value = object[key] { merged[key] = value }
            }
        }

        if existingCount == 0 {
            return ([], DiscoverySource(id: identifier, name: name, path: primary, status: .notFound))
        }
        if foundPaths.isEmpty {
            return ([], DiscoverySource(id: identifier, name: name, path: primary, status: .unreadable))
        }

        // Environment variables override files, matching Claude Code's own order.
        for key in allEnvKeys {
            if let value = environment[key], !value.isEmpty { merged[key] = value }
        }

        let origin = EndpointOrigin(sourceID: identifier, displayName: name, path: foundPaths.last, pointer: "env")
        let endpoints = endpoints(fromEnv: merged, origin: origin, label: name)
        guard !endpoints.isEmpty else {
            return ([], DiscoverySource(
                id: identifier,
                name: name,
                path: foundPaths.joined(separator: ", "),
                status: .unsupported,
                endpointCount: 0,
                message: L10n.pick(zh: "未配置自定义 Base URL 或 API 凭据（可能使用 OAuth 登录）。", en: "No custom base URL or API credential configured (may use OAuth).")
            ))
        }
        let baseURL = stringValue(merged["ANTHROPIC_BASE_URL"]) ?? "https://api.anthropic.com"

        return (endpoints, DiscoverySource(
            id: identifier,
            name: name,
            path: foundPaths.joined(separator: ", "),
            status: .found,
            endpointCount: endpoints.count,
            message: "Base URL: \(Redactor.scrubURL(baseURL))"
        ))
    }

    /// Builds Anthropic-wire endpoints from an `ANTHROPIC_*` environment block.
    public static func endpoints(
        fromEnv env: [String: Any],
        origin: EndpointOrigin,
        label: String,
        defaultBaseURL: String = "https://api.anthropic.com"
    ) -> [ProbeEndpoint] {
        let explicitBase = stringValue(env["ANTHROPIC_BASE_URL"])
        let baseURL = explicitBase ?? defaultBaseURL
        let provider = ProviderInference.kind(from: baseURL, baseURL: baseURL)

        let auth: AuthConfig
        if let token = stringValue(env["ANTHROPIC_AUTH_TOKEN"]) {
            auth = AuthConfig(style: .bearer, secret: .inline(token))
        } else if let key = stringValue(env["ANTHROPIC_API_KEY"]) {
            auth = AuthConfig(style: .header, headerName: "x-api-key", secret: .inline(key))
        } else {
            auth = AuthConfig(style: .header, headerName: "x-api-key", secret: .none)
        }

        let modelKeys = [
            "ANTHROPIC_MODEL",
            "ANTHROPIC_DEFAULT_OPUS_MODEL",
            "ANTHROPIC_DEFAULT_SONNET_MODEL",
            "ANTHROPIC_DEFAULT_HAIKU_MODEL",
            "ANTHROPIC_DEFAULT_FABLE_MODEL",
            "CLAUDE_CODE_SUBAGENT_MODEL",
        ]
        var models: [String] = []
        for key in modelKeys {
            if let text = stringValue(env[key]), !text.isEmpty { models.append(text) }
        }
        if explicitBase == nil && auth.secret.isNone && models.isEmpty {
            return []
        }
        if models.isEmpty { models = ["claude-sonnet-4-5"] }

        var seen = Set<String>()
        let uniqueModels = models.filter { seen.insert($0).inserted }

        return uniqueModels.map { model in
            ProbeEndpoint(
                name: "\(label) · \(model)",
                provider: provider,
                wireAPI: .anthropicMessages,
                baseURL: baseURL,
                model: model,
                auth: auth,
                origin: origin,
                knownModels: models,
                tags: [label]
            )
        }
    }

    static func stringValue(_ any: Any?) -> String? {
        switch any {
        case let value as String where !value.isEmpty: return value
        case let value as Int: return "\(value)"
        case let value as Double: return "\(value)"
        case let value as NSNumber: return value.stringValue
        default: return nil
        }
    }
}

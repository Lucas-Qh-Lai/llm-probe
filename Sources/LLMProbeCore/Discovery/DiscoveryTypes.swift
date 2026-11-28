import Foundation

/// A local agent application the app knows how to read.
public struct DiscoverySource: Identifiable, Sendable, Hashable {
    public enum Status: String, Sendable {
        case found
        case notFound = "not-found"
        case unreadable
        case unsupported

        public var displayName: String {
            switch self {
            case .found: return "Found"
            case .notFound: return "Not installed"
            case .unreadable: return "Unreadable"
            case .unsupported: return "Skipped"
            }
        }
    }

    public var id: String
    public var name: String
    public var path: String
    public var status: Status
    public var endpointCount: Int
    public var message: String?

    public init(id: String, name: String, path: String, status: Status, endpointCount: Int = 0, message: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.status = status
        self.endpointCount = endpointCount
        self.message = message
    }

    public var abbreviatedPath: String { PathTools.abbreviate(path) }
}

/// Result of one discovery sweep.
public struct DiscoveryResult: Sendable {
    public var endpoints: [ProbeEndpoint]
    public var sources: [DiscoverySource]
    public var scannedAt: Date

    public init(endpoints: [ProbeEndpoint] = [], sources: [DiscoverySource] = [], scannedAt: Date = Date()) {
        self.endpoints = endpoints
        self.sources = sources
        self.scannedAt = scannedAt
    }

    /// De-duplicates endpoints discovered from several configs, keeping the
    /// richest entry and merging the origins together.
    public static func dedupe(_ endpoints: [ProbeEndpoint]) -> [ProbeEndpoint] {
        var ordered: [ProbeEndpoint] = []
        var indicesByKey: [String: [Int]] = [:]
        for endpoint in endpoints {
            let key = endpoint.dedupeKey
            let fp = endpoint.credentialFingerprint
            let candidates = indicesByKey[key] ?? []
            let matchIndex = candidates.first { idx in
                let existingFP = ordered[idx].credentialFingerprint
                return existingFP == nil || fp == nil || existingFP == fp
            }
            if let index = matchIndex {
                var existing = ordered[index]
                var origins = existing.tags
                if let origin = endpoint.origin, !origins.contains(origin.displayName) {
                    origins.append(origin.displayName)
                }
                existing.tags = origins
                existing.declaredContextWindow = existing.declaredContextWindow ?? endpoint.declaredContextWindow
                existing.declaredMaxOutputTokens = existing.declaredMaxOutputTokens ?? endpoint.declaredMaxOutputTokens
                if existing.knownModels.isEmpty { existing.knownModels = endpoint.knownModels }
                for (k, v) in endpoint.extraHeaders where existing.extraHeaders[k] == nil {
                    existing.extraHeaders[k] = v
                }
                for (k, v) in endpoint.queryParams where existing.queryParams[k] == nil {
                    existing.queryParams[k] = v
                }
                if existing.auth.secret.isNone, !endpoint.auth.secret.isNone {
                    existing.auth = endpoint.auth
                } else if case .environment = existing.auth.secret, case .inline = endpoint.auth.secret {
                    existing.auth = endpoint.auth
                }
                ordered[index] = existing
            } else {
                indicesByKey[key, default: []].append(ordered.count)
                var value = endpoint
                if let origin = endpoint.origin, !value.tags.contains(origin.displayName) {
                    value.tags = value.tags.isEmpty ? [origin.displayName] : value.tags
                }
                ordered.append(value)
            }
        }
        return ordered
    }
}

/// Shared helpers for turning loose provider keys into `ProviderKind`.
public enum ProviderInference {
    public static func kind(from identifier: String, baseURL: String? = nil) -> ProviderKind {
        let haystack = (identifier + " " + (baseURL ?? "")).lowercased()
        if haystack.contains("openai-compatible") || haystack.contains("openai_compatible") {
            let trimmed = (baseURL ?? "").lowercased()
            if !trimmed.isEmpty, !trimmed.contains("api.openai.com") {
                return kind(from: trimmed, baseURL: nil)
            }
            return .custom
        }
        // Specific hosts / vendors must precede generic `openai` (e.g. Groq's `/openai/v1` or Azure OpenAI).
        let table: [(String, ProviderKind, Bool)] = [
            ("azure", .azureOpenAI, false),
            ("groq", .groq, false),
            ("openrouter", .openrouter, false),
            ("anthropic", .anthropic, false),
            ("claude", .anthropic, false),
            ("generativelanguage", .google, false),
            ("google", .google, false),
            ("gemini", .google, false),
            ("deepseek", .deepseek, false),
            ("moonshot", .moonshot, false),
            ("kimi", .moonshot, false),
            ("zhipu", .zhipu, false),
            ("bigmodel", .zhipu, false),
            ("z.ai", .zhipu, false),
            ("zai", .zhipu, true),
            ("glm", .zhipu, true),
            ("dashscope", .dashscope, false),
            ("qwen", .dashscope, false),
            ("minimax", .minimax, false),
            ("xiaomi", .xiaomi, false),
            ("mimo", .xiaomi, true),
            ("iflow", .iflow, false),
            ("xinliu", .iflow, false),
            ("siliconflow", .siliconflow, false),
            ("mistral", .mistral, false),
            ("api.x.ai", .xai, false),
            ("x.ai", .xai, true),
            ("xai", .xai, true),
            ("together", .together, false),
            ("fireworks", .fireworks, false),
            ("perplexity", .perplexity, false),
            ("cerebras", .cerebras, false),
            ("ollama", .ollama, false),
            ("lmstudio", .lmstudio, false),
            ("lm-studio", .lmstudio, false),
            ("mlx", .mlx, true),
            ("vllm", .vllm, false),
            ("litellm", .litellm, false),
            ("one-api", .oneapi, false),
            ("oneapi", .oneapi, false),
            ("new-api", .oneapi, false),
            ("command-code", .commandCode, false),
            ("commandcode", .commandCode, false),
            ("command code", .commandCode, false),
            ("openai", .openai, false),
        ]
        let tokens = Set(haystack.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        for (needle, kind, requireToken) in table {
            if requireToken {
                if tokens.contains(needle) { return kind }
            } else if haystack.contains(needle) {
                return kind
            }
        }
        return .custom
    }

    /// Guesses the wire API from a base URL and an optional explicit hint.
    public static func wireAPI(hint: String?, provider: ProviderKind, baseURL: String? = nil) -> WireAPI {
        if let hint {
            switch hint.lowercased() {
            case "chat", "chat_completions", "chat-completions", "openai-chat", "openai", "openai-completions", "openai_legacy": return .openAIChat
            case "responses", "openai-responses", "openai_chatgpt_responses", "codex_responses": return .openAIResponses
            case "messages", "anthropic", "anthropic-messages", "anthropic_messages": return .anthropicMessages
            case "gemini", "google", "generatecontent", "google-generative-ai", "vertexai": return .googleGemini
            case "ollama": return .ollamaChat
            default: break
            }
        }
        if let baseURL {
            let lowered = baseURL.lowercased()
            if lowered.contains("anthropic") { return .anthropicMessages }
            if lowered.contains("generativelanguage.googleapis.com") { return .googleGemini }
        }
        if provider == .anthropic { return .anthropicMessages }
        if provider == .google { return .googleGemini }
        if provider == .ollama { return .ollamaChat }
        return .openAIChat
    }

    /// Best-effort authentication style for a vendor.
    public static func authStyle(provider: ProviderKind, wireAPI: WireAPI) -> AuthConfig.Style {
        switch wireAPI {
        case .anthropicMessages, .googleGemini: return .none
        default: return .bearer
        }
    }
}

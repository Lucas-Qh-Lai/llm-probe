import Foundation

/// Reads Google Gemini CLI configuration (`~/.gemini/settings.json`, `~/.gemini/.env`).
public enum GeminiCLIReader {
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let home = PathTools.homeDirectory
        let settingsPath = home + "/.gemini/settings.json"
        let envPath = home + "/.gemini/.env"
        let identifier = "gemini-cli"
        let name = "Gemini CLI"

        guard PathTools.isReadableFile(settingsPath) || PathTools.isReadableFile(envPath) else {
            return ([], DiscoverySource(id: identifier, name: name, path: settingsPath, status: .notFound))
        }

        let dotEnvValues: [String: String] = parseDotEnv(PathTools.readText(envPath))
        var model: String?
        if let text = PathTools.readText(settingsPath),
           let settings = MiniJSONC.parse(text) {
            if let rawModel = settings["model"] as? String {
                model = rawModel
            } else if let rawModel = settings["model"] as? [String: Any] {
                model = rawModel["name"] as? String
            }
        }

        // Prefer lazy `.environment(name)` for live env vars instead of persisting them as `.inline`.
        var secret: SecretSource = .none
        for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY"] {
            if let envVal = environment[key], !envVal.trimmingCharacters(in: .whitespaces).isEmpty {
                secret = .environment(key)
                break
            }
        }
        if secret.isNone {
            for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY"] {
                if let fileVal = dotEnvValues[key], !fileVal.isEmpty {
                    secret = .inline(fileVal)
                    break
                }
            }
        }

        let explicitModel = environment["GEMINI_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? dotEnvValues["GEMINI_MODEL"]
        let resolvedModel = explicitModel ?? model ?? "gemini-2.5-pro"
        let baseURL = environment["GEMINI_BASE_URL"].flatMap { $0.isEmpty ? nil : $0 }
            ?? environment["GOOGLE_GEMINI_BASE_URL"].flatMap { $0.isEmpty ? nil : $0 }
            ?? dotEnvValues["GEMINI_BASE_URL"]
            ?? dotEnvValues["GOOGLE_GEMINI_BASE_URL"]
            ?? "https://generativelanguage.googleapis.com/v1beta"
        let provider = ProviderInference.kind(from: baseURL, baseURL: baseURL)

        let auth = secret.isNone ? AuthConfig(style: .none) : AuthConfig(style: .header, headerName: "x-goog-api-key", secret: secret)
        let endpoint = ProbeEndpoint(
            name: "Gemini CLI · \(resolvedModel)",
            provider: provider == .custom ? .google : provider,
            wireAPI: .googleGemini,
            baseURL: baseURL,
            model: resolvedModel,
            auth: auth,
            origin: EndpointOrigin(sourceID: identifier, displayName: name, path: settingsPath, pointer: "model"),
            knownModels: [resolvedModel],
            tags: ["gemini-cli"]
        )
        return ([endpoint], DiscoverySource(
            id: identifier,
            name: name,
            path: settingsPath,
            status: .found,
            endpointCount: 1,
            message: secret.isNone ? L10n.pick(zh: "环境变量和 .env 中都没有找到 API Key。", en: "No API key found in the environment or .env.") : nil
        ))
    }

    /// Minimal `KEY=value` reader for `.env` files (supports `export ` and inline comments).
    static func parseDotEnv(_ text: String?) -> [String: String] {
        guard let text else { return [:] }
        var values: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[line.startIndex..<equals]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                if value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            } else if let hashIndex = value.firstIndex(of: "#") {
                value = String(value[..<hashIndex]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty, !value.isEmpty { values[key] = value }
        }
        return values
    }
}

/// Reads Continue configuration (`~/.continue/config.yaml`, `config.json[c]`).
public enum ContinueReader {
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let home = PathTools.homeDirectory
        let candidates = [
            home + "/.continue/config.yaml",
            home + "/.continue/config.yml",
            home + "/.continue/config.jsonc",
            home + "/.continue/config.json",
        ]
        let identifier = "continue"
        let name = "Continue"
        guard let path = candidates.first(where: { PathTools.isReadableFile($0) }) else {
            return ([], DiscoverySource(id: identifier, name: name, path: home + "/.continue/config.json", status: .notFound))
        }
        guard let object = ConfigDecoding.dictionary(at: path) else {
            return ([], DiscoverySource(id: identifier, name: name, path: path, status: .unreadable))
        }
        let models = (object["models"] as? [[String: Any]]) ?? []
        var endpoints: [ProbeEndpoint] = []
        for entry in models {
            let model = (entry["model"] as? String) ?? (entry["title"] as? String) ?? ""
            guard !model.isEmpty else { continue }
            let providerID = (entry["provider"] as? String) ?? "custom"
            var baseURL = (entry["apiBase"] as? String) ?? ""
            let provider = ProviderInference.kind(from: providerID, baseURL: baseURL)
            if baseURL.isEmpty { baseURL = provider.defaultBaseURL ?? "" }
            guard !baseURL.isEmpty else { continue }
            let wireAPI = ProviderInference.wireAPI(hint: entry["apiType"] as? String, provider: provider, baseURL: baseURL)
            var auth = AuthConfig(style: .bearer)
            if let rawKey = entry["apiKey"] as? String, !rawKey.isEmpty {
                if let envName = envVarName(rawKey) {
                    auth.secret = .environment(envName)
                } else {
                    auth.secret = .inline(rawKey)
                }
            }
            if wireAPI == .anthropicMessages {
                auth.style = .header
                auth.headerName = "x-api-key"
            } else if wireAPI == .googleGemini {
                auth.style = .header
                auth.headerName = "x-goog-api-key"
            }
            endpoints.append(ProbeEndpoint(
                name: "Continue · \(entry["title"] as? String ?? model)",
                provider: provider,
                wireAPI: wireAPI,
                baseURL: baseURL,
                model: model,
                auth: auth,
                origin: EndpointOrigin(sourceID: identifier, displayName: name, path: path, pointer: "models"),
                tags: ["continue"]
            ))
        }
        return (endpoints, DiscoverySource(
            id: identifier,
            name: name,
            path: path,
            status: endpoints.isEmpty ? .unsupported : .found,
            endpointCount: endpoints.count
        ))
    }

    private static func envVarName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("${"), trimmed.hasSuffix("}") {
            let inner = String(trimmed.dropFirst(2).dropLast())
            return isEnvIdentifier(inner) ? inner : nil
        }
        if trimmed.hasPrefix("$") {
            let inner = String(trimmed.dropFirst())
            return isEnvIdentifier(inner) ? inner : nil
        }
        return nil
    }

    private static func isEnvIdentifier(_ s: String) -> Bool {
        guard let first = s.first, first.isLetter || first == "_" else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

/// Reads Aider configuration (CWD `.aider.conf.yml`, `~/.aider.conf.yml`).
public enum AiderReader {
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let home = PathTools.homeDirectory
        // CWD config overrides user home config in Aider.
        let candidates = [FileManager.default.currentDirectoryPath + "/.aider.conf.yml", home + "/.aider.conf.yml"]
        let identifier = "aider"
        let name = "Aider"
        guard let path = candidates.first(where: { PathTools.isReadableFile($0) }) else {
            return ([], DiscoverySource(id: identifier, name: name, path: candidates[1], status: .notFound))
        }
        guard let text = PathTools.readText(path) else {
            return ([], DiscoverySource(id: identifier, name: name, path: path, status: .unreadable))
        }
        let parsed = MiniYAML.parse(text) ?? [:]
        var values: [String: String] = parseSimpleYAML(text)
        for (k, v) in parsed {
            if let s = v as? String { values[k] = s }
        }

        let explicitBase = values["openai-api-base"] ?? values["openai_api_base"] ?? environment["OPENAI_API_BASE"].flatMap { $0.isEmpty ? nil : $0 }
        var models: [String] = []
        for key in ["model", "weak-model", "editor-model"] {
            if let value = values[key] ?? environment[key.uppercased().replacingOccurrences(of: "-", with: "_")], !value.isEmpty {
                models.append(value)
            }
        }
        var seen = Set<String>()
        models = models.filter { seen.insert($0).inserted }
        guard !models.isEmpty else {
            return ([], DiscoverySource(id: identifier, name: name, path: path, status: .unsupported, message: L10n.pick(zh: "没有配置模型。", en: "No model configured.")))
        }

        let firstModel = models[0].lowercased()
        let isAnthropic = explicitBase == nil && (firstModel.hasPrefix("anthropic/") || firstModel.hasPrefix("claude"))
        let isGemini = explicitBase == nil && (firstModel.hasPrefix("gemini/") || firstModel.hasPrefix("gemini-"))

        let wireAPI: WireAPI
        let provider: ProviderKind
        let baseURL: String
        var auth = AuthConfig(style: .bearer)

        if isAnthropic {
            wireAPI = .anthropicMessages
            provider = .anthropic
            baseURL = ProviderKind.anthropic.defaultBaseURL ?? "https://api.anthropic.com/v1"
            auth.style = .header
            auth.headerName = "x-api-key"
            if let key = values["anthropic-api-key"], !key.isEmpty {
                auth.secret = .inline(key)
            } else if let key = environment["ANTHROPIC_API_KEY"], !key.isEmpty {
                auth.secret = .environment("ANTHROPIC_API_KEY")
            }
        } else if isGemini {
            wireAPI = .googleGemini
            provider = .google
            baseURL = ProviderKind.google.defaultBaseURL ?? "https://generativelanguage.googleapis.com/v1beta"
            auth.style = .header
            auth.headerName = "x-goog-api-key"
            if let key = values["gemini-api-key"], !key.isEmpty {
                auth.secret = .inline(key)
            } else if let key = environment["GEMINI_API_KEY"], !key.isEmpty {
                auth.secret = .environment("GEMINI_API_KEY")
            }
        } else {
            wireAPI = .openAIChat
            baseURL = explicitBase ?? "https://api.openai.com/v1"
            provider = ProviderInference.kind(from: baseURL, baseURL: baseURL)
            if let key = values["openai-api-key"], !key.isEmpty {
                auth.secret = .inline(key)
            } else if let key = environment["OPENAI_API_KEY"], !key.isEmpty {
                auth.secret = .environment("OPENAI_API_KEY")
            }
        }

        let endpoints = models.map { model in
            ProbeEndpoint(
                name: "Aider · \(model)",
                provider: provider,
                wireAPI: wireAPI,
                baseURL: baseURL,
                model: model,
                auth: auth,
                origin: EndpointOrigin(sourceID: identifier, displayName: name, path: path, pointer: "model"),
                tags: ["aider"]
            )
        }
        return (endpoints, DiscoverySource(id: identifier, name: name, path: path, status: .found, endpointCount: endpoints.count))
    }

    /// Handles the flat `key: value` subset of YAML that Aider uses.
    static func parseSimpleYAML(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("-"), let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !((value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'"))) {
                if let hash = value.range(of: " #")?.lowerBound {
                    value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
                }
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !key.isEmpty, !value.isEmpty { values[key] = value }
        }
        return values
    }
}

/// Surfaces credentials that exist only as environment variables, so a user can
/// test a vendor without writing a config file.
public enum EnvironmentReader {
    /// Well-known model ids used only when a provider exposes no catalog and the
    /// user has not set an explicit model variable. They are labelled as guesses.
    static let fallbackModels: [ProviderKind: String] = [
        .openai: "gpt-4o-mini",
        .anthropic: "claude-sonnet-4-5",
        .google: "gemini-2.5-flash",
        .openrouter: "openai/gpt-4o-mini",
        .deepseek: "deepseek-chat",
        .moonshot: "moonshot-v1-8k",
        .zhipu: "glm-4-plus",
        .dashscope: "qwen-plus",
        .minimax: "MiniMax-Text-01",
        .xiaomi: "mimo-v2-flash",
        .iflow: "qwen3-coder-plus",
        .siliconflow: "deepseek-ai/DeepSeek-V3",
        .groq: "llama-3.3-70b-versatile",
        .mistral: "mistral-large-latest",
        .xai: "grok-4",
        .together: "meta-llama/Llama-3.3-70B-Instruct-Turbo",
        .fireworks: "accounts/fireworks/models/llama-v3p3-70b-instruct",
        .perplexity: "sonar",
        .cerebras: "llama-3.3-70b",
    ]

    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let identifier = "environment"
        let name = "Environment variables"
        var endpoints: [ProbeEndpoint] = []

        for provider in ProviderKind.allCases where provider != .custom {
            let names = provider.keyEnvironmentNames + provider.keyEnvironmentPrefixes
            guard let keyName = names.first(where: { name in
                guard let value = environment[name] else { return false }
                return !value.trimmingCharacters(in: .whitespaces).isEmpty
            }), environment[keyName] != nil else { continue }

            let vendorPrefix = provider.rawValue.uppercased().replacingOccurrences(of: "-", with: "_")
            let baseCandidates = [
                "\(vendorPrefix)_BASE_URL",
                "\(vendorPrefix)_API_BASE",
            ]
            let customBase = baseCandidates.compactMap { environment[$0] }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let baseURL = customBase ?? provider.defaultBaseURL else { continue }

            let modelCandidates = [
                "\(vendorPrefix)_MODEL",
                keyName.replacingOccurrences(of: "_API_KEY", with: "_MODEL")
                    .replacingOccurrences(of: "_AUTH_TOKEN", with: "_MODEL")
                    .replacingOccurrences(of: "_KEY", with: "_MODEL"),
            ]
            let explicitModel = modelCandidates.compactMap { environment[$0] }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let model = explicitModel ?? fallbackModels[provider]
            guard let model, !model.isEmpty else { continue }

            let wire = provider.defaultWireAPI
            var auth = AuthConfig(style: .bearer, secret: .environment(keyName))
            if wire == .anthropicMessages {
                auth = AuthConfig(style: .header, headerName: "x-api-key", secret: .environment(keyName))
            } else if wire == .googleGemini {
                auth = AuthConfig(style: .header, headerName: "x-goog-api-key", secret: .environment(keyName))
            }
            endpoints.append(ProbeEndpoint(
                name: "\(provider.displayName) · \(model)",
                provider: provider,
                wireAPI: wire,
                baseURL: baseURL,
                model: model,
                auth: auth,
                origin: EndpointOrigin(sourceID: identifier, displayName: name, path: nil, pointer: keyName),
                knownModels: [model],
                tags: ["$\(keyName)"],
                notes: explicitModel == nil ? "Model guessed; edit it to match your account." : nil
            ))
        }

        return (endpoints, DiscoverySource(
            id: identifier,
            name: name,
            path: "process environment",
            status: endpoints.isEmpty ? .notFound : .found,
            endpointCount: endpoints.count,
            message: endpoints.isEmpty ? L10n.pick(zh: "环境变量中没有找到任何 provider 凭据。", en: "No provider credentials found in the environment.") : nil
        ))
    }
}

import Foundation

/// Reads OpenCode configuration (`~/.config/opencode/opencode.json[c]`, `~/.local/share/opencode/auth.json`).
public enum OpenCodeConfigReader {
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> (endpoints: [ProbeEndpoint], source: DiscoverySource) {
        let home = PathTools.homeDirectory
        let xdgConfig = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : PathTools.expand($0, environment: environment) }
        let xdgData = environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : PathTools.expand($0, environment: environment) }
        let explicitConfig = environment["OPENCODE_CONFIG"].flatMap { $0.isEmpty ? nil : PathTools.expand($0, environment: environment) }

        let configDir = xdgConfig ?? (home + "/.config")
        let candidates = [
            explicitConfig,
            configDir + "/opencode/opencode.jsonc",
            configDir + "/opencode/opencode.json",
            home + "/.opencode/opencode.jsonc",
            home + "/.opencode/opencode.json",
        ].compactMap { $0 }

        let identifier = "opencode"
        let name = "OpenCode"
        guard let path = candidates.first(where: { PathTools.isReadableFile($0) }) else {
            return ([], DiscoverySource(id: identifier, name: name, path: configDir + "/opencode/opencode.json", status: .notFound))
        }
        guard let text = PathTools.readText(path),
              let object = MiniJSONC.parse(text) else {
            return ([], DiscoverySource(id: identifier, name: name, path: path, status: .unreadable))
        }

        let authPath = (xdgData ?? (home + "/.local/share")) + "/opencode/auth.json"
        let authStore = (PathTools.readText(authPath).flatMap { MiniJSONC.parse($0) }) ?? [:]
        let rootModel = object["model"] as? String

        var result: [ProbeEndpoint] = []
        let providers = object["provider"] as? [String: Any] ?? [:]
        for (providerID, raw) in providers.sorted(by: { $0.key < $1.key }) {
            guard let table = raw as? [String: Any] else { continue }
            let origin = EndpointOrigin(sourceID: identifier, displayName: name, path: path, pointer: "provider.\(providerID)")
            result.append(contentsOf: endpoints(
                fromProvider: table,
                providerID: providerID,
                origin: origin,
                credential: credential(for: providerID, store: authStore),
                rootModelHint: rootModel,
                label: name
            ))
        }

        return (result, DiscoverySource(
            id: identifier,
            name: name,
            path: path,
            status: result.isEmpty ? .unsupported : .found,
            endpointCount: result.count,
            message: result.isEmpty ? L10n.pick(zh: "未找到带 baseURL 的 provider。", en: "No provider with a baseURL was found.") : nil
        ))
    }

    /// Builds endpoints for one opencode provider entry. Shared with the CC Switch
    /// reader, which stores the same provider shape for its opencode slots.
    public static func endpoints(
        fromProvider table: [String: Any],
        providerID: String,
        origin: EndpointOrigin,
        credential: String? = nil,
        rootModelHint: String? = nil,
        label: String
    ) -> [ProbeEndpoint] {
        let options = table["options"] as? [String: Any] ?? table
        let baseURL = (options["baseURL"] as? String) ?? (options["base_url"] as? String) ?? (table["baseURL"] as? String) ?? ""
        guard !baseURL.isEmpty else { return [] }

        let displayName = (table["name"] as? String) ?? providerID
        let provider = ProviderInference.kind(from: providerID + " " + displayName, baseURL: baseURL)
        let npm = (table["npm"] as? String) ?? ""
        let wireHint: String?
        if npm.contains("anthropic") {
            wireHint = "anthropic"
        } else if npm.contains("google") {
            wireHint = "gemini"
        } else {
            wireHint = nil
        }
        let wireAPI = ProviderInference.wireAPI(hint: wireHint, provider: provider, baseURL: baseURL)

        let secret: SecretSource
        if let rawInline = (options["apiKey"] as? String) ?? (options["api_key"] as? String), !rawInline.isEmpty {
            secret = parseSecretExpression(rawInline)
        } else if let credential, !credential.isEmpty {
            secret = parseSecretExpression(credential)
        } else {
            secret = .none
        }

        var auth = AuthConfig(style: .bearer, secret: secret)
        switch wireAPI {
        case .anthropicMessages:
            auth.style = .header
            auth.headerName = "x-api-key"
        case .googleGemini:
            auth.style = .header
            auth.headerName = "x-goog-api-key"
        default:
            break
        }

        var models: [String] = []
        if let modelTable = table["models"] as? [String: Any] {
            models = modelTable.keys.sorted()
        }
        if let single = table["model"] as? String, !single.isEmpty {
            models.insert(single, at: 0)
        }
        if models.isEmpty, let rootModelHint, !rootModelHint.isEmpty {
            let prefix = providerID + "/"
            if rootModelHint.hasPrefix(prefix) {
                let suffix = String(rootModelHint.dropFirst(prefix.count))
                if !suffix.isEmpty { models.append(suffix) }
            }
        }
        var seen = Set<String>()
        models = models.filter { !$0.isEmpty && seen.insert($0).inserted }
        if models.isEmpty { return [] }

        return models.map { model in
            ProbeEndpoint(
                name: "\(label) · \(displayName) · \(model)",
                provider: provider,
                wireAPI: wireAPI,
                baseURL: baseURL,
                model: model,
                auth: auth,
                origin: origin,
                knownModels: models,
                tags: [label]
            )
        }
    }

    private static func parseSecretExpression(_ raw: String) -> SecretSource {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{env:"), trimmed.hasSuffix("}") {
            let envName = String(trimmed.dropFirst(5).dropLast()).trimmingCharacters(in: .whitespaces)
            if !envName.isEmpty { return .environment(envName) }
        }
        if trimmed.hasPrefix("${"), trimmed.hasSuffix("}") {
            let envName = String(trimmed.dropFirst(2).dropLast()).trimmingCharacters(in: .whitespaces)
            if !envName.isEmpty { return .environment(envName) }
        }
        if trimmed.hasPrefix("$"), trimmed.count > 1 {
            let envName = String(trimmed.dropFirst())
            if envName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                return .environment(envName)
            }
        }
        return .inline(trimmed)
    }

    /// opencode keeps raw keys in `auth.json` under the provider id.
    public static func credential(for providerID: String, store: [String: Any]) -> String? {
        guard let entry = store[providerID] as? [String: Any] else { return nil }
        if let key = entry["key"] as? String, !key.isEmpty { return key }
        if let access = entry["access"] as? String, !access.isEmpty { return access }
        return nil
    }
}

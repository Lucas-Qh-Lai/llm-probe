import Foundation
import LLMProbeCore

// LLMProbe command line interface.
//
// The CLI shares the whole engine with the macOS app, which keeps behaviour
// identical and makes the tool scriptable (CI smoke tests, cron health checks).

let arguments = Array(CommandLine.arguments.dropFirst())

/// Pins the CLI to English before anything is printed.
///
/// LLMProbe is bilingual in the macOS app and English only on the command line.
/// The engine builds its summaries while a probe executes rather than while
/// serialising, so the language is pinned once here at start-up: half a report
/// in each language is worse than either.
func pinEnglishOutput() {
    LanguageSettings.shared.pinCommandLineLanguage()
}

func printUsage() {
    let text = """
    LLMProbe \(LLMProbeVersion.short) — local upstream health, speed and capability probe

    USAGE
      llmprobe discover [--json] [--no-local] [--no-env]
      llmprobe import [--no-local] [--no-env]
      llmprobe probe --index <n> [--plan free|quick|deep] [--json] [--context-search] [--no-local] [--no-env]
      llmprobe probe --id <uuid> [--plan free|quick|deep] [--json] [--context-search]
      llmprobe probe --all [--plan quick] [--json] [--no-local] [--no-env]
      llmprobe probe --url <base-url> --model <model> [options]
      llmprobe list-sources
      llmprobe selftest [--json]
      llmprobe version
      llmprobe help

    Every command that reads the machine takes the same safety switches:
    nothing is written unless you pass --save or use `import`, and no output ever
    contains a credential (`Redactor` masks them on the way out).

    PROBE OPTIONS
      --url <url>            Base URL, for example https://api.openai.com/v1
      --model <model>        Model id
      --wire <api>           openai-chat | openai-responses | anthropic-messages | google-gemini | ollama
      --key <secret>         Inline credential (prefer --key-env)
      --key-env <NAME>       Read the credential from an environment variable
      --plan <name>          free (no completion tokens), quick (default), deep
      --samples <n>          Streaming samples for the speed median
      --context-search       Measure the context window with a payload search (spends input tokens)
      --timeout <seconds>    Per-request timeout, default 45
      --json                 Machine readable output
      --save                 Remember the endpoint in ~/Library/Application Support/LLMProbe

    LANGUAGE
      The CLI prints English only, so scripts and agents can match on stable
      strings whatever the Mac is set to. The bilingual interface, including
      Chinese, lives in the macOS app.

    EXIT CODES
      0 healthy · 1 degraded or unhealthy · 2 usage or discovery error

    AGENT USAGE
      `llmprobe probe --url ... --model ... --plan free --json` is safe to call
      from an agent or a cron job: it spends no completion tokens, prints one
      JSON document and never asks a question.
    """
    print(text)
}

/// Orders verdicts from best to worst so batch runs can report the worst one.
func severity(_ verdict: HealthVerdict) -> Int {
    switch verdict {
    case .healthy: return 0
    case .degraded: return 1
    case .unhealthy: return 2
    case .unknown: return 3
    }
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((Redactor.scrub(message) + "\n").utf8))
    exit(code)
}

struct Options {
    var flags: Set<String> = []
    var values: [String: String] = [:]
    var positional: [String] = []

    init(_ raw: [String]) {
        var index = 0
        let valueFlags: Set<String> = [
            "url", "model", "wire", "key", "key-env", "plan",
            "index", "id", "samples", "timeout", "context-upper", "name",
        ]
        while index < raw.count {
            let token = raw[index]
            if token == "-h" {
                flags.insert("h")
                index += 1
                continue
            }
            if token == "-v" {
                flags.insert("v")
                index += 1
                continue
            }
            if token.hasPrefix("--") {
                let rawName = String(token.dropFirst(2))
                if let eq = rawName.firstIndex(of: "=") {
                    let name = String(rawName[..<eq])
                    let val = String(rawName[rawName.index(after: eq)...])
                    if valueFlags.contains(name) {
                        values[name] = val
                        index += 1
                        continue
                    }
                    fail("Unknown option --\(name)")
                }
                if valueFlags.contains(rawName) {
                    if index + 1 < raw.count {
                        values[rawName] = raw[index + 1]
                        index += 2
                        continue
                    }
                    fail("Missing value for --\(rawName)")
                }
                flags.insert(rawName)
                index += 1
                continue
            }
            if token.hasPrefix("-"), token.count > 1 {
                fail("Unknown option \(token). Use long flags such as --help.")
            }
            positional.append(token)
            index += 1
        }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func value(_ key: String) -> String? { values[key] }

    func int(_ key: String) -> Int? {
        guard let raw = values[key] else { return nil }
        guard let parsed = Int(raw) else { fail("Invalid integer for --\(key): '\(raw)'") }
        return parsed
    }

    func double(_ key: String) -> Double? {
        guard let raw = values[key] else { return nil }
        guard let parsed = Double(raw), parsed.isFinite else { fail("Invalid number for --\(key): '\(raw)'") }
        return parsed
    }
}

/// Rejects options and stray positional arguments a command does not implement.
func validate(_ options: Options, command: String, flags: Set<String>, values: Set<String> = []) {
    let unknownFlags = options.flags.subtracting(flags).subtracting(["help", "h"]).sorted().map { "--\($0)" }
    let unknownValues = Set(options.values.keys).subtracting(values).sorted().map { "--\($0)" }
    let unknown = (unknownFlags + unknownValues).sorted()
    guard unknown.isEmpty else {
        let noun = unknown.count == 1 ? "option" : "options"
        fail("Unknown \(noun) for `\(command)`: \(unknown.joined(separator: ", ")). Run `llmprobe help` for the supported options.")
    }
    let extraPositional = options.positional.dropFirst()
    if !extraPositional.isEmpty {
        fail("Unexpected argument(s) for `\(command)`: \(extraPositional.joined(separator: " "))")
    }
}

func plan(from options: Options) -> ProbePlan {
    let name = options.value("plan") ?? "quick"
    var selected: ProbePlan
    switch name {
    case "free": selected = .free
    case "deep": selected = .deep
    case "quick": selected = .quick
    default: fail("Unknown plan '\(name)'. Use free, quick or deep.")
    }
    if let samples = options.int("samples") {
        guard samples >= 1 else { fail("--samples must be at least 1") }
        selected.speedSamples = max(1, min(10, samples))
    }
    if let timeout = options.double("timeout") {
        guard timeout > 0 else { fail("--timeout must be positive") }
        selected.requestTimeout = timeout
    }
    if options.has("context-search") { selected.enableContextSearch = true }
    if let upper = options.int("context-upper") {
        guard upper >= 1_024 else { fail("--context-upper must be at least 1024") }
        selected.contextSearchUpperBound = max(2_048, upper)
    }
    return selected
}

func wireAPI(from raw: String?) -> WireAPI? {
    guard let raw else { return nil }
    switch raw.lowercased() {
    case "openai-chat", "chat", "chat-completions": return .openAIChat
    case "openai-responses", "responses": return .openAIResponses
    case "anthropic-messages", "anthropic", "messages": return .anthropicMessages
    case "google-gemini", "gemini", "google": return .googleGemini
    case "ollama": return .ollamaChat
    default: fail("Unknown wire API '\(raw)'. Use openai-chat, openai-responses, anthropic-messages, google-gemini or ollama.")
    }
}

func secretsFor(_ endpoints: [ProbeEndpoint]) -> [String] {
    var secrets: [String] = []
    for endpoint in endpoints {
        if let resolved = SecretResolver.resolve(endpoint.auth.secret) {
            secrets.append(resolved)
        }
        secrets.append(contentsOf: endpoint.extraHeaders.values)
        secrets.append(contentsOf: endpoint.auth.extraHeaders.values)
    }
    return secrets
}

func jsonString(_ value: Any, knownSecrets: [String] = []) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return Redactor.scrub(text, knownSecrets: knownSecrets)
}

func endpointJSON(_ endpoint: ProbeEndpoint, knownSecrets: [String] = []) -> [String: Any] {
    var object: [String: Any] = [
        "id": endpoint.id.uuidString,
        "name": Redactor.scrub(endpoint.name, knownSecrets: knownSecrets),
        "provider": endpoint.provider.rawValue,
        "wire_api": endpoint.wireAPI.rawValue,
        "base_url": Redactor.scrubURL(endpoint.baseURL, knownSecrets: knownSecrets),
        "model": endpoint.model,
        "auth": endpoint.auth.label,
        "local": endpoint.isLocalHost,
    ]
    if let context = endpoint.declaredContextWindow { object["declared_context_window"] = context }
    if let maxOutput = endpoint.declaredMaxOutputTokens { object["declared_max_output_tokens"] = maxOutput }
    if let origin = endpoint.origin { object["origin"] = origin.shortDescription }
    if !endpoint.tags.isEmpty { object["tags"] = endpoint.tags }
    return object
}

/// Terminal columns a string occupies. CJK and full-width forms take two cells.
func displayWidth(_ text: String) -> Int {
    var width = 0
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF,
             0x20000...0x3FFFD:
            width += 2
        default:
            width += 1
        }
    }
    return width
}

func outcomeLine(_ outcome: ProbeOutcome, knownSecrets: [String]) -> String {
    let symbol: String
    switch outcome.status {
    case .passed: symbol = "PASS"
    case .warning: symbol = "WARN"
    case .failed: symbol = "FAIL"
    case .unsupported: symbol = "N/A "
    case .skipped: symbol = "SKIP"
    }
    let name = outcome.kind.localizedName
    let pad = String(repeating: " ", count: max(0, 24 - displayWidth(name)))
    return "  \(symbol)  \(name)\(pad)\(Redactor.scrub(outcome.summary, knownSecrets: knownSecrets))"
}

func reportJSON(_ report: EndpointReport, knownSecrets: [String] = []) -> [String: Any] {
    var capabilities: [String: String] = [:]
    for (capability, level) in report.capabilityMatrix { capabilities[capability.rawValue] = level.rawValue }
    var outcomes: [[String: Any]] = []
    for outcome in report.outcomes {
        var entry: [String: Any] = [
            "kind": outcome.kind.rawValue,
            "status": outcome.status.rawValue,
            "summary": Redactor.scrub(outcome.summary, knownSecrets: knownSecrets),
            "duration_ms": (outcome.durationMS * 10).rounded() / 10,
            "input_tokens": outcome.metrics.inputTokens,
            "output_tokens": outcome.metrics.outputTokens,
        ]
        if let ttft = outcome.metrics.timeToFirstTokenMS { entry["ttft_ms"] = (ttft * 10).rounded() / 10 }
        if let speed = outcome.metrics.outputTokensPerSecond { entry["output_tokens_per_second"] = (speed * 10).rounded() / 10 }
        if let failure = outcome.failure {
            entry["failure_category"] = failure.category.rawValue
            if let status = failure.httpStatus { entry["http_status"] = status }
            entry["failure_message"] = Redactor.scrub(failure.message, knownSecrets: knownSecrets)
        }
        outcomes.append(entry)
    }
    let metrics = report.totalMetrics
    return [
        "endpoint": endpointJSON(report.endpoint, knownSecrets: knownSecrets),
        "verdict": report.verdict.rawValue,
        "started_at": ISO8601DateFormatter().string(from: report.startedAt),
        "duration_ms": (report.durationMS * 10).rounded() / 10,
        "tokens": [
            "input": metrics.inputTokens,
            "output": metrics.outputTokens,
            "total": metrics.totalTokens,
        ],
        "capabilities": capabilities,
        "outcomes": outcomes,
    ]
}

func printReport(_ report: EndpointReport, json: Bool, knownSecrets: [String]) {
    if json {
        print(jsonString(reportJSON(report, knownSecrets: knownSecrets), knownSecrets: knownSecrets))
        return
    }
    print("")
    print(Redactor.scrub(report.endpoint.name, knownSecrets: knownSecrets))
    print("  \(report.endpoint.wireAPI.localizedName) · \(Redactor.scrubURL(report.endpoint.baseURL, knownSecrets: knownSecrets)) · \(report.endpoint.model)")
    if let origin = report.endpoint.origin { print("  from \(origin.shortDescription)") }
    print("")
    for outcome in report.outcomes { print(outcomeLine(outcome, knownSecrets: knownSecrets)) }
    print("")
    let metrics = report.totalMetrics
    var parts: [String] = [report.verdict.localizedName]
    parts.append("\(Int(report.durationMS)) ms")
    parts.append("\(metrics.totalTokens) tokens")
    if let ttft = metrics.timeToFirstTokenMS { parts.append("TTFT \(Int(ttft)) ms") }
    if let speed = metrics.outputTokensPerSecond { parts.append(String(format: "%.1f tok/s", speed)) }
    print("  " + L10n.pick(zh: "结论：", en: "Verdict: ") + parts.joined(separator: " · "))

    let supported = report.capabilityEvidence.filter { $0.level == .supported }.map { $0.capability.localizedName }
    let unsupported = report.capabilityEvidence.filter { $0.level == .unsupported }.map { $0.capability.localizedName }
    if !supported.isEmpty {
        print("  " + L10n.pick(zh: "支持：", en: "Supported:   ") + supported.joined(separator: ", "))
    }
    if !unsupported.isEmpty {
        print("  " + L10n.pick(zh: "不支持：", en: "Not supported: ") + unsupported.joined(separator: ", "))
    }
    print("")
}

// MARK: - Commands

let options = Options(arguments)
pinEnglishOutput()

let command: String
if let first = options.positional.first {
    command = first
} else if options.has("version") || options.has("v") {
    command = "version"
} else {
    command = "help"
}

if command != "help", options.has("help") || options.has("h") {
    printUsage()
    exit(0)
}

switch command {
case "help":
    validate(options, command: "help", flags: ["help", "h"])
    printUsage()

case "version":
    validate(options, command: "version", flags: ["version", "v"])
    print("LLMProbe \(LLMProbeVersion.short)")

case "list-sources":
    validate(options, command: "list-sources", flags: [])
    for source in ConfigDiscovery.knownSources() {
        let present = source.path == "process environment" || source.path == "127.0.0.1" || PathTools.isReadableFile(source.path)
        let mark = present ? "found" : "—"
        print(String(format: "%-22s %-8s %@", (source.name as NSString).utf8String!, (mark as NSString).utf8String!, PathTools.abbreviate(source.path)))
    }

case "selftest":
    validate(options, command: "selftest", flags: ["json"])
    let report = SelfTest.run()
    if options.has("json") {
        let failures = report.failures.map { ["check": $0.check, "detail": $0.detail] }
        print(jsonString([
            "passed": report.passed,
            "checks_run": report.checksRun,
            "failures": failures,
            "duration_ms": (report.durationMS * 100).rounded() / 100,
        ]))
    } else {
        for failure in report.failures {
            print("FAIL  \(failure.check)\n      \(failure.detail)")
        }
        let status = report.passed ? "passed" : "failed"
        print("selftest \(status): \(report.checksRun - report.failures.count)/\(report.checksRun) checks in \(Int(report.durationMS)) ms")
    }
    exit(report.passed ? 0 : 1)

case "discover":
    validate(options, command: "discover", flags: ["json", "no-local", "no-env"])
    let result = await ConfigDiscovery.scan(
        includeLocalServers: !options.has("no-local"),
        includeEnvironment: !options.has("no-env")
    )
    let secrets = secretsFor(result.endpoints)
    if options.has("json") {
        print(jsonString([
            "endpoints": result.endpoints.map { endpointJSON($0, knownSecrets: secrets) },
            "sources": result.sources.map { source in
                [
                    "id": source.id,
                    "name": source.name,
                    "path": source.abbreviatedPath,
                    "status": source.status.rawValue,
                    "endpoints": source.endpointCount,
                    "message": Redactor.scrub(source.message ?? "", knownSecrets: secrets),
                ] as [String: Any]
            },
        ], knownSecrets: secrets))
        break
    }

    print("")
    print(L10n.pick(zh: "检测到的 Agent 配置", en: "Detected agent configurations"))
    print("")
    for source in result.sources {
        let status = source.status.localizedName
        let path = source.abbreviatedPath
        let line = "  \(source.name.padding(toLength: 22, withPad: " ", startingAt: 0))\(status.padding(toLength: 14, withPad: " ", startingAt: 0))\(source.endpointCount) " + L10n.pick(zh: "个端点", en: "endpoint(s)") + "   \(path)"
        print(line)
        if let message = source.message, source.status != .notFound {
            print("      \(Redactor.scrub(message, knownSecrets: secrets))")
        }
    }

    print("")
    print(L10n.pick(zh: "端点（\(result.endpoints.count)）", en: "Endpoints (\(result.endpoints.count))"))
    print("")
    let header = L10n.pick(zh: "  #   厂商               协议        模型                               Base URL", en: "  #   provider           wire        model                              base URL")
    print(header)
    for (index, endpoint) in result.endpoints.enumerated() {
        let provider = endpoint.provider.localizedName.padding(toLength: 17, withPad: " ", startingAt: 0)
        let wire = endpoint.wireAPI.localizedShortName.padding(toLength: 12, withPad: " ", startingAt: 0)
        let model = String(endpoint.model.prefix(32)).padding(toLength: 35, withPad: " ", startingAt: 0)
        print("  \(String(format: "%-3d", index)) \(provider)\(wire)\(model)\(Redactor.scrubURL(endpoint.baseURL, knownSecrets: secrets))")
    }
    print("")
    print(L10n.pick(zh: "运行 `llmprobe probe --index <n> --plan quick` 测试其中一个。", en: "Run `llmprobe probe --index <n> --plan quick` to test one."))
    print("")

case "import":
    validate(options, command: "import", flags: ["no-local", "no-env"])
    let result = await ConfigDiscovery.scan(
        includeLocalServers: !options.has("no-local"),
        includeEnvironment: !options.has("no-env")
    )
    let loaded = EndpointStoreFile.loadWithStatus()
    if let err = loaded.errorMessage {
        FileHandle.standardError.write(Data(("Warning: \(err)\n").utf8))
    }
    var state = loaded.state
    var byKey: [String: Int] = [:]
    for (index, endpoint) in state.endpoints.enumerated() { byKey[endpoint.dedupeKey] = index }
    var added = 0
    for endpoint in result.endpoints where byKey[endpoint.dedupeKey] == nil {
        byKey[endpoint.dedupeKey] = state.endpoints.count
        state.endpoints.append(endpoint)
        added += 1
    }
    state.lastDiscovery = Date()
    if state.selectedID == nil { state.selectedID = state.endpoints.first?.id }
    let saved = EndpointStoreFile.save(state)
    print("Imported \(added) new endpoint(s); \(state.endpoints.count) total.")
    print("State file: \(PathTools.abbreviate(EndpointStoreFile.stateURL.path))")
    exit(saved ? 0 : 2)

case "probe":
    validate(
        options,
        command: "probe",
        flags: ["json", "save", "all", "context-search", "no-local", "no-env"],
        values: ["url", "model", "wire", "key", "key-env", "plan", "index", "samples", "timeout", "context-upper", "name", "id"]
    )
    let selectedPlan = plan(from: options)
    let loaded = EndpointStoreFile.loadWithStatus()
    if let err = loaded.errorMessage {
        FileHandle.standardError.write(Data(("Warning: \(err)\n").utf8))
    }
    var state = loaded.state
    var targets: [ProbeEndpoint] = []

    if let url = options.value("url") {
        guard let model = options.value("model"), !model.isEmpty else { fail("--url requires --model") }
        guard let parsedURL = URL(string: url),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsedURL.host?.isEmpty == false else {
            fail("Invalid --url '\(url)'. Expected a full http(s) URL.")
        }
        let provider = ProviderInference.kind(from: url, baseURL: url)
        let resolvedWire = wireAPI(from: options.value("wire")) ?? ProviderInference.wireAPI(hint: nil, provider: provider, baseURL: url)
        var secret: SecretSource = .none
        if let envName = options.value("key-env"), !envName.isEmpty { secret = .environment(envName) }
        else if let key = options.value("key"), !key.isEmpty { secret = .inline(key) }
        var auth = AuthConfig(style: secret.isNone ? .none : .bearer, secret: secret)
        if !secret.isNone {
            if resolvedWire == .anthropicMessages {
                auth.style = .header
                auth.headerName = "x-api-key"
            } else if resolvedWire == .googleGemini {
                auth.style = .header
                auth.headerName = "x-goog-api-key"
            }
        }
        targets = [ProbeEndpoint(
            name: options.value("name") ?? "\(provider.displayName) · \(model)",
            provider: provider,
            wireAPI: resolvedWire,
            baseURL: url,
            model: model,
            auth: auth,
            tags: ["CLI import"]
        )]
    } else {
        let discovery = await ConfigDiscovery.scan(
            includeLocalServers: !options.has("no-local"),
            includeEnvironment: !options.has("no-env")
        )
        if options.has("all") {
            targets = discovery.endpoints
            if targets.isEmpty {
                if options.has("json") {
                    print(jsonString(["verdict": "unknown", "count": 0, "reports": []]))
                    exit(2)
                }
                fail("No endpoints discovered to probe.")
            }
        } else if let index = options.int("index") {
            guard index >= 0, index < discovery.endpoints.count else { fail("Index \(index) is out of range (0..<\(discovery.endpoints.count))") }
            targets = [discovery.endpoints[index]]
        } else if let id = options.value("id") {
            guard let uuid = UUID(uuidString: id) else { fail("Invalid UUID for --id: '\(id)'") }
            guard let match = discovery.endpoints.first(where: { $0.id == uuid }) ?? state.endpoints.first(where: { $0.id == uuid }) else {
                fail("No endpoint with id \(id)")
            }
            targets = [match]
        } else {
            fail("Specify --index <n>, --all, --id <uuid>, or --url with --model. Run `llmprobe discover` first.")
        }
    }

    let json = options.has("json")
    let allSecrets = secretsFor(targets)
    var collected: [EndpointReport] = []
    var worst = HealthVerdict.healthy
    for target in targets {
        let engine = ProbeEngine()
        let report = await engine.run(endpoint: target, plan: selectedPlan, cache: state.cache)
        if json && targets.count > 1 {
            collected.append(report)
        } else {
            printReport(report, json: json, knownSecrets: allSecrets)
        }
        state.cache.store(report)
        if severity(report.verdict) > severity(worst) { worst = report.verdict }
        if options.has("save") {
            if let existingIdx = state.endpoints.firstIndex(where: { $0.dedupeKey == target.dedupeKey }) {
                var updated = target
                updated.id = state.endpoints[existingIdx].id
                updated.createdAt = state.endpoints[existingIdx].createdAt
                state.endpoints[existingIdx] = updated
            } else {
                state.endpoints.append(target)
            }
        }
    }
    if json && targets.count > 1 {
        let payload: [String: Any] = [
            "verdict": worst.rawValue,
            "count": collected.count,
            "reports": collected.map { reportJSON($0, knownSecrets: allSecrets) },
        ]
        print(jsonString(payload, knownSecrets: allSecrets))
    }
    if options.has("save") {
        state.lastDiscovery = Date()
        if !EndpointStoreFile.save(state) {
            FileHandle.standardError.write(Data("Warning: failed to write state file.\n".utf8))
        }
    }
    switch worst {
    case .healthy: exit(0)
    case .degraded, .unhealthy, .unknown: exit(1)
    }

default:
    printUsage()
    exit(2)
}

import Foundation

// MARK: - Translation Engine Providers (DeepL, DeepLX, Azure, Google, Caiyun, NiuTrans, Volcengine, LLM)

public enum TranslationEngineKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case deepl = "deepl"
    case deeplx = "deeplx"
    case azure = "azure"
    case google = "google"
    case caiyun = "caiyun"
    case niutrans = "niutrans"
    case llm = "llm"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepl: return "DeepL 官方 API"
        case .deeplx: return "DeepLX / 自建代理"
        case .azure: return "Microsoft Azure 翻译"
        case .google: return "Google Cloud 翻译"
        case .caiyun: return "彩云小译"
        case .niutrans: return "小牛翻译 (NiuTrans)"
        case .llm: return "使用已配置的 AI 模型快译"
        }
    }

    public var shortName: String {
        switch self {
        case .deepl: return "DeepL"
        case .deeplx: return "DeepLX"
        case .azure: return "Azure"
        case .google: return "Google"
        case .caiyun: return "彩云"
        case .niutrans: return "小牛"
        case .llm: return "AI 快译"
        }
    }

    public var subtitle: String {
        switch self {
        case .deepl: return "自动识别 :fx 免费/Pro 端点，支持免费 context 上下文消歧"
        case .deeplx: return "兼容 DeepLX POST /translate 端点，可填自建 URL 与可选 Token"
        case .azure: return "支持官方 Key + Region（如 eastasia），免费层月额度高"
        case .google: return "Google Cloud Translation v2 API Key，支持自定义代理 Base URL"
        case .caiyun: return "彩云科技官方 Token，英文口语与文章直译极简接入"
        case .niutrans: return "小牛翻译 API Key，国内直连极速稳定"
        case .llm: return "复用你选择的 LLM Provider，低温度纯输出自然中文译文"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepl: return "https://api-free.deepl.com"
        case .deeplx: return "http://127.0.0.1:1188/translate"
        case .azure: return "https://api.cognitive.microsofttranslator.com"
        case .google: return "https://translation.googleapis.com/language/translate/v2"
        case .caiyun: return "https://api.interpreter.caiyunai.com/v1/translator"
        case .niutrans: return "https://api.niutrans.com/NiuTransServer/translation"
        case .llm: return ""
        }
    }

    public var needsAPIKey: Bool {
        switch self {
        case .deeplx, .llm: return false
        default: return true
        }
    }

    public var supportsRegion: Bool {
        self == .azure
    }

    public var keychainAccount: String {
        "translator_key_\(rawValue)"
    }
}

public struct TranslationProviderConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: String { kind.rawValue }
    public var kind: TranslationEngineKind
    public var enabled: Bool
    public var baseURL: String
    public var region: String // Used by Azure (e.g. "eastasia" / "global")
    public var useContextParam: Bool // DeepL free context parameter

    public init(
        kind: TranslationEngineKind,
        enabled: Bool = false,
        baseURL: String? = nil,
        region: String = "",
        useContextParam: Bool = true
    ) {
        self.kind = kind
        self.enabled = enabled
        self.baseURL = baseURL ?? kind.defaultBaseURL
        self.region = region
        self.useContextParam = useContextParam
    }

    public var hasAPIKey: Bool {
        KeychainStore.hasValue(account: kind.keychainAccount)
    }

    public var isReady: Bool {
        if kind == .llm { return true }
        if kind == .deeplx { return !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return hasAPIKey
    }

    public static func defaults() -> [TranslationProviderConfig] {
        [
            TranslationProviderConfig(kind: .deepl, enabled: true),
            TranslationProviderConfig(kind: .llm, enabled: true),
            TranslationProviderConfig(kind: .caiyun, enabled: false),
            TranslationProviderConfig(kind: .niutrans, enabled: false),
            TranslationProviderConfig(kind: .azure, enabled: false, region: "eastasia"),
            TranslationProviderConfig(kind: .google, enabled: false),
            TranslationProviderConfig(kind: .deeplx, enabled: false),
        ]
    }
}

// MARK: - LLM AI Explain Providers (3 Protocol Adapters + 13 Built-in Presets + Custom)

public enum LLMProtocolKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case openAICompatible = "openai-compatible"
    case anthropic = "anthropic"
    case gemini = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容协议"
        case .anthropic: return "Anthropic Messages API"
        case .gemini: return "Google Gemini 原生 API"
        }
    }
}

public struct LLMProviderPreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let group: String
    public let protocolKind: LLMProtocolKind
    public let defaultBaseURL: String
    public let defaultModel: String
    public let suggestedModels: [String]
    public let note: String

    public static let all: [LLMProviderPreset] = [
        LLMProviderPreset(
            id: "openai",
            name: "OpenAI 官方",
            group: "海外一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini",
            suggestedModels: ["gpt-4o-mini", "gpt-4o", "gpt-4.1-mini", "gpt-4.1"],
            note: "OpenAI 标准 Chat Completions 接口"
        ),
        LLMProviderPreset(
            id: "deepseek",
            name: "DeepSeek 官方",
            group: "国内一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.deepseek.com/v1",
            defaultModel: "deepseek-chat",
            suggestedModels: ["deepseek-chat", "deepseek-reasoner"],
            note: "国内直连、中文语感解析极佳、成本极低"
        ),
        LLMProviderPreset(
            id: "anthropic",
            name: "Anthropic (Claude)",
            group: "海外一线",
            protocolKind: .anthropic,
            defaultBaseURL: "https://api.anthropic.com",
            defaultModel: "claude-3-5-haiku-latest",
            suggestedModels: ["claude-3-5-haiku-latest", "claude-sonnet-4-20250514", "claude-3-7-sonnet-latest"],
            note: "英语长难句与语感拆解表现细腻"
        ),
        LLMProviderPreset(
            id: "gemini",
            name: "Google Gemini 官方",
            group: "海外一线",
            protocolKind: .gemini,
            defaultBaseURL: "https://generativelanguage.googleapis.com",
            defaultModel: "gemini-2.5-flash",
            suggestedModels: ["gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.5-pro"],
            note: "速度飞快，Google AI Studio 提供免费/高性价比档位"
        ),
        LLMProviderPreset(
            id: "openrouter",
            name: "OpenRouter 聚合",
            group: "聚合网关",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://openrouter.ai/api/v1",
            defaultModel: "google/gemini-2.5-flash",
            suggestedModels: ["google/gemini-2.5-flash", "anthropic/claude-3.5-haiku", "deepseek/deepseek-chat", "openai/gpt-4o-mini"],
            note: "一个 API Key 畅用全网海外主流模型"
        ),
        LLMProviderPreset(
            id: "siliconflow",
            name: "硅基流动 (SiliconFlow)",
            group: "聚合网关",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.siliconflow.cn/v1",
            defaultModel: "deepseek-ai/DeepSeek-V3",
            suggestedModels: ["deepseek-ai/DeepSeek-V3", "Qwen/Qwen2.5-72B-Instruct", "Qwen/Qwen3-32B"],
            note: "国内热门开源模型聚合，直连高速"
        ),
        LLMProviderPreset(
            id: "dashscope",
            name: "阿里云百炼 (通义千问)",
            group: "国内一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            defaultModel: "qwen-plus",
            suggestedModels: ["qwen-turbo", "qwen-plus", "qwen-max"],
            note: "阿里 DashScope OpenAI 兼容端点"
        ),
        LLMProviderPreset(
            id: "zhipu",
            name: "智谱 AI (GLM)",
            group: "国内一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://open.bigmodel.cn/api/paas/v4",
            defaultModel: "glm-4-flash",
            suggestedModels: ["glm-4-flash", "glm-4-air", "glm-4-plus"],
            note: "GLM-4-Flash 响应快且支持高性价比档"
        ),
        LLMProviderPreset(
            id: "moonshot",
            name: "Moonshot (Kimi)",
            group: "国内一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.moonshot.cn/v1",
            defaultModel: "moonshot-v1-8k",
            suggestedModels: ["moonshot-v1-8k", "kimi-k2-0711-preview"],
            note: "月之暗面长上下文友好"
        ),
        LLMProviderPreset(
            id: "groq",
            name: "Groq 极速推理",
            group: "海外一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.groq.com/openai/v1",
            defaultModel: "llama-3.3-70b-versatile",
            suggestedModels: ["llama-3.3-70b-versatile", "llama-3.1-8b-instant"],
            note: "极低首字延迟，查词秒出流式反馈"
        ),
        LLMProviderPreset(
            id: "xai",
            name: "xAI (Grok)",
            group: "海外一线",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.x.ai/v1",
            defaultModel: "grok-3-mini",
            suggestedModels: ["grok-3-mini", "grok-3"],
            note: "实时互联网俚语和 X 平台热词理解强"
        ),
        LLMProviderPreset(
            id: "litellm",
            name: "自建网关 (LiteLLM / NewAPI)",
            group: "自有与中转",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://llm.example.com/v1",
            defaultModel: "gpt-4o-mini",
            suggestedModels: ["gpt-4o-mini", "deepseek-chat", "gemini-2.5-flash", "claude-3-5-haiku-latest"],
            note: "适用于 LiteLLM、One-API / New-API、vLLM、Ollama 等自建统一网关"
        ),
        LLMProviderPreset(
            id: "custom",
            name: "自定义 OpenAI 兼容站点",
            group: "自有与中转",
            protocolKind: .openAICompatible,
            defaultBaseURL: "https://api.example.com/v1",
            defaultModel: "gpt-4o-mini",
            suggestedModels: [],
            note: "适用于任意 OpenAI 兼容中转站、Ollama 或本地推理服务"
        ),
    ]
}

public struct LLMProviderConfig: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var presetId: String
    public var name: String
    public var protocolKind: LLMProtocolKind
    public var baseURL: String
    public var model: String
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString,
        presetId: String,
        name: String,
        protocolKind: LLMProtocolKind,
        baseURL: String,
        model: String,
        enabled: Bool = true
    ) {
        self.id = id
        self.presetId = presetId
        self.name = name
        self.protocolKind = protocolKind
        self.baseURL = baseURL
        self.model = model
        self.enabled = enabled
    }

    public var keychainAccount: String {
        "llm_key_\(id)"
    }

    public var hasAPIKey: Bool {
        KeychainStore.hasValue(account: keychainAccount)
    }

    public var engineIdentifier: String {
        "\(presetId):\(model)"
    }

    public static func fromPreset(_ preset: LLMProviderPreset) -> LLMProviderConfig {
        LLMProviderConfig(
            id: preset.id == "custom" ? "custom_\(UUID().uuidString.prefix(8))" : preset.id,
            presetId: preset.id,
            name: preset.name,
            protocolKind: preset.protocolKind,
            baseURL: preset.defaultBaseURL,
            model: preset.defaultModel,
            enabled: true
        )
    }

    public static func defaults() -> [LLMProviderConfig] {
        let initialIds = ["openai", "deepseek", "anthropic", "gemini", "openrouter", "siliconflow", "litellm"]
        return initialIds.compactMap { pid in
            LLMProviderPreset.all.first(where: { $0.id == pid }).map {
                LLMProviderConfig.fromPreset($0)
            }
        }
    }
}

// MARK: - Speech & Neural Audio Track Providers (Groq Whisper ASR + Deepgram Aura-2 TTS / Nova-3 ASR)

public enum SpeechAlignmentPriority: String, CaseIterable, Codable, Identifiable, Sendable {
    case groqFirst = "groq_first"
    case deepgramFirst = "deepgram_first"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .groqFirst: return "Groq 优先 · Deepgram 备选"
        case .deepgramFirst: return "Deepgram 优先 · Groq 备选"
        }
    }

    public var shortName: String {
        switch self {
        case .groqFirst: return "Groq 优先"
        case .deepgramFirst: return "Deepgram 优先"
        }
    }
}

public struct DeepgramVoicePreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let genderAndAccent: String
    public let styleNote: String

    public static let defaultVoiceId = "aura-2-thalia-en"

    /// Official verified Deepgram Aura-2 English voices (`/v1/speak?model=aura-2-*-en`).
    public static let curated: [DeepgramVoicePreset] = [
        DeepgramVoicePreset(
            id: "aura-2-thalia-en",
            name: "Thalia",
            genderAndAccent: "美音女声",
            styleNote: "清晰自信 · 自然轻快（默认）"
        ),
        DeepgramVoicePreset(
            id: "aura-2-andromeda-en",
            name: "Andromeda",
            genderAndAccent: "美音女声",
            styleNote: "松弛灵动 · 播客对话感"
        ),
        DeepgramVoicePreset(
            id: "aura-2-helena-en",
            name: "Helena",
            genderAndAccent: "美音女声",
            styleNote: "温和亲切 · 故事感强"
        ),
        DeepgramVoicePreset(
            id: "aura-2-athena-en",
            name: "Athena",
            genderAndAccent: "美音女声",
            styleNote: "沉稳知性 · 适合外刊长文"
        ),
        DeepgramVoicePreset(
            id: "aura-2-cora-en",
            name: "Cora",
            genderAndAccent: "美音女声",
            styleNote: "柔和流畅 · 叙事舒缓"
        ),
        DeepgramVoicePreset(
            id: "aura-2-apollo-en",
            name: "Apollo",
            genderAndAccent: "美音男声",
            styleNote: "自然舒展 · 日常口语分享"
        ),
        DeepgramVoicePreset(
            id: "aura-2-arcas-en",
            name: "Arcas",
            genderAndAccent: "美音男声",
            styleNote: "清朗顺滑 · 科技与商业评论"
        ),
        DeepgramVoicePreset(
            id: "aura-2-orion-en",
            name: "Orion",
            genderAndAccent: "美音男声",
            styleNote: "温和沉静 · 适合慢速精听"
        ),
        DeepgramVoicePreset(
            id: "aura-2-draco-en",
            name: "Draco",
            genderAndAccent: "英音男声",
            styleNote: "温暖磁性 · 地道英伦叙事"
        ),
    ]
}

public struct SpeechAudioConfig: Codable, Equatable, Sendable {
    public static let groqKeychainAccount = "speech_key_groq"
    public static let deepgramKeychainAccount = "speech_key_deepgram"

    public static let defaultGroqEndpoint = "https://api.groq.com/openai/v1/audio/transcriptions"
    public static let defaultGroqModel = "whisper-large-v3-turbo"
    public static let defaultDeepgramSpeakEndpoint = "https://api.deepgram.com/v1/speak"
    public static let defaultDeepgramListenEndpoint = "https://api.deepgram.com/v1/listen"
    public static let defaultDeepgramASRModel = "nova-3"

    public var groqEnabled: Bool = true
    public var groqEndpoint: String = SpeechAudioConfig.defaultGroqEndpoint
    public var groqModel: String = SpeechAudioConfig.defaultGroqModel

    public var deepgramEnabled: Bool = true
    public var deepgramSpeakEndpoint: String = SpeechAudioConfig.defaultDeepgramSpeakEndpoint
    public var deepgramListenEndpoint: String = SpeechAudioConfig.defaultDeepgramListenEndpoint
    public var deepgramASRModel: String = SpeechAudioConfig.defaultDeepgramASRModel
    public var deepgramVoiceId: String = DeepgramVoicePreset.defaultVoiceId

    public var alignmentPriority: SpeechAlignmentPriority = .groqFirst
    /// Explicit per-origin user consent set (`scheme://host:port`) before uploading Groq/Deepgram keys to any server.
    public var authorizedCloudSyncOrigins: Set<String> = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.groqEnabled = (try? c.decode(Bool.self, forKey: .groqEnabled)) ?? true
        let gEp = (try? c.decode(String.self, forKey: .groqEndpoint))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.groqEndpoint = gEp.isEmpty ? Self.defaultGroqEndpoint : gEp
        let gModel = (try? c.decode(String.self, forKey: .groqModel))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.groqModel = gModel.isEmpty ? Self.defaultGroqModel : gModel

        self.deepgramEnabled = (try? c.decode(Bool.self, forKey: .deepgramEnabled)) ?? true
        let dgSpeak = (try? c.decode(String.self, forKey: .deepgramSpeakEndpoint))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.deepgramSpeakEndpoint = dgSpeak.isEmpty ? Self.defaultDeepgramSpeakEndpoint : dgSpeak
        let dgListen = (try? c.decode(String.self, forKey: .deepgramListenEndpoint))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.deepgramListenEndpoint = dgListen.isEmpty ? Self.defaultDeepgramListenEndpoint : dgListen
        let dgAsr = (try? c.decode(String.self, forKey: .deepgramASRModel))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.deepgramASRModel = dgAsr.isEmpty ? Self.defaultDeepgramASRModel : dgAsr
        let rawVoice = (try? c.decode(String.self, forKey: .deepgramVoiceId)) ?? DeepgramVoicePreset.defaultVoiceId
        self.deepgramVoiceId = Self.sanitizedVoiceId(rawVoice)
        self.alignmentPriority = (try? c.decode(SpeechAlignmentPriority.self, forKey: .alignmentPriority)) ?? .groqFirst
        let rawOrigins = (try? c.decode(Set<String>.self, forKey: .authorizedCloudSyncOrigins)) ?? []
        self.authorizedCloudSyncOrigins = Set(rawOrigins.compactMap { ServerOriginGuard.canonicalOrigin(for: $0) })
    }

    public func isCloudSyncAuthorized(forOrigin rawOrigin: String?) -> Bool {
        guard let raw = rawOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let canon = ServerOriginGuard.canonicalOrigin(for: raw) else {
            return false
        }
        return authorizedCloudSyncOrigins.contains(canon)
    }

    @discardableResult
    public mutating func setCloudSyncAuthorized(_ authorized: Bool, forOrigin rawOrigin: String?) -> Bool {
        guard let raw = rawOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let canon = ServerOriginGuard.canonicalOrigin(for: raw) else {
            return false
        }
        if authorized {
            return authorizedCloudSyncOrigins.insert(canon).inserted
        } else {
            return authorizedCloudSyncOrigins.remove(canon) != nil
        }
    }

    public static func sanitizedVoiceId(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validChars = cleaned.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        guard !cleaned.isEmpty, validChars, cleaned.count <= 48 else {
            return DeepgramVoicePreset.defaultVoiceId
        }
        return cleaned
    }

    public var hasGroqKey: Bool {
        KeychainStore.hasValue(account: Self.groqKeychainAccount)
    }

    public var hasDeepgramKey: Bool {
        KeychainStore.hasValue(account: Self.deepgramKeychainAccount)
    }

    public var isGroqReady: Bool {
        groqEnabled && hasGroqKey
    }

    public var isDeepgramReady: Bool {
        deepgramEnabled && hasDeepgramKey
    }

    public var canRunASRAlignment: Bool {
        isGroqReady || isDeepgramReady
    }

    public var statusSummaryLabel: String {
        switch (isGroqReady, isDeepgramReady) {
        case (true, true): return "Groq + Deepgram"
        case (true, false): return "Groq"
        case (false, true): return "Deepgram"
        case (false, false): return "系统朗读"
        }
    }
}

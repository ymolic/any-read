<div align="center">

<img src="ios/Resources/AppIcon-512.png" width="96" height="96" alt="Any Read Icon" />

# Any Read（随阅）

**原生 iOS / iPadOS 英语精读阅读器 + 零依赖 MCP 自动供稿服务**

把 YouTube、TikTok、抖音、播客、英文外刊与纸质书页，一键变成词级对齐的沉浸式精读内容。

[![Platform](https://img.shields.io/badge/iOS%2015%2B%20%C2%B7%20iPadOS%2015%2B-111827?style=flat-square&logo=apple&logoColor=white)](#构建-ios--ipados-客户端)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](ios/)
[![Node 24](https://img.shields.io/badge/Node%2024-零%20npm%20依赖-339933?style=flat-square&logo=nodedotjs&logoColor=white)](server/)
[![MCP](https://img.shields.io/badge/MCP-OAuth%202.1-4F46E5?style=flat-square)](mcp/README.md)
[![License](https://img.shields.io/badge/License-MIT-D97706?style=flat-square)](LICENSE)

**[English](README.md)** · **简体中文**

<br />

<img src="docs/screenshots/hero-showcase.png" width="100%" alt="Any Read 实机总览" />

</div>

## 项目简介

大多数人难以坚持英文原版精读，不是因为缺乏毅力，而是**在视频播放器、字幕工具、词典、翻译软件和背单词 App 之间频繁切屏，彻底打碎了阅读心流**。

**Any Read** 将「AI 整理入库 → 沉浸精读精听 → 间隔记忆留存」收拢在同一个原生体验中：

- **100% 纯离线单机模式** —— 无需部署任何服务端即可直接装入 iPhone / iPad 使用：内置 123,641 词离线 ECDICT 词库、端上离线拍照 Vision OCR、本地视频原声抽轨与 FSRS-5 记忆调度全部在设备端独立运行。
- **自托管远程 MCP 模式** —— 一条 Docker 命令启动零第三方依赖的 Node 24 服务端，在 Claude、Cursor、Codex 或 ChatGPT 填入 `https://read.example.com/mcp` 并点击浏览器「允许访问」，即可让 AI 助手把清洗好的双语字幕与对齐音轨自动同步到手机与 iPad。

---

## 核心亮点

### 1. 四层点按原地查词与流式 AI 精讲

<img src="docs/screenshots/feature-lookup-ai.png" width="100%" alt="四层原地查词浮层与流式 AI 语境精讲" />

- **字形坐标锚定、正文零跳动**：点按任意单词即可通过 UIKit TextKit `firstRect(for:)` 在字形正下方弹出紧凑浮层，支持 **词 · 短语 · 整句 · 整段** 四档切换与左右扩词，保持正文 **120Hz** 丝滑滚动不偏移。
- **0ms 离线词典 + 语境快译**：内置裁剪自 `skywind3000/ECDICT` 的只读 SQLite（**123,641 词条、56,578 词形还原、25,000 高频短语**），配合 **DeepL** 上下文消歧快译与 Apple 系统牛津词典兜底。
- **流式 AI 语境精讲**：内置 `OpenAI 兼容`、`Anthropic`、`Gemini` 三套 SSE 流式协议适配器与 13 家模型预设（OpenAI、DeepSeek、Claude、Gemini、OpenRouter、硅基流动、Groq、LiteLLM 及自定义），拆解语境微妙语义、地道替换与造句模板。

### 2. 词级对齐原声 & 拟真精听跟读

<img src="docs/screenshots/feature-audio-tools.png" width="100%" alt="词级对齐拟真精听与本篇跨篇生词抽屉" />

- **原声剥离与词级强制对齐**：端上（`AVAssetReader`）或服务端（`ffmpeg`）提取单声道 `.m4a`，经 **Groq `whisper-large-v3-turbo`**（异常或超限自动降级 **Deepgram `nova-3`**）提取词级时间轴，由稀有双词锚点 LIS + 带状模糊 DP 算法精准映射每句 `start_ms / end_ms`。
- **Deepgram `Aura-2` 拟真合成**：按 `<= 1,800` 字符自然句段并发合成并插入 `350ms` 呼吸气口，一次生成多端共享，配套 **500 MiB LRU** 本地缓存与 `HTTP 206 Range` 流式加载。
- **影子跟读与文章索引**：支持 `原声 / 拟真 / 系统` 一键切换、点句跳播、`0.75×–1.3×` 保调变速、单句循环跟读，以及文章大纲、地道短语与「跨篇重逢」生词速览。

### 3. 跨文章生词语境网 & 纯 Swift 6 FSRS-5

<img src="docs/screenshots/feature-vocab-fsrs.png" width="100%" alt="跨文章多语境重逢与 FSRS-5 语境挖空复习" />

- **词形感知 `O(1)` 高亮与原句定位**：后台预展开 56,578 条词形屈折族（收藏 `boil` 自动高亮正文中的 `boils` / `boiled`，滚动热路径零 SQLite 查询），跨文章汇总每次遇见该词的真实原句，支持一键跳回对应文章精准段落。
- **19 参数 FSRS-5 间隔重复**：支持「看词回忆」与「语境挖空默写」（首字母遮罩提示 + 翻转零跳变槽位）、`忘记 / 模糊 / 记得 / 秒懂` 四档真实间隔预估、iPad 实体键盘快捷键（`Space` / `1–4` / `R`）及时间戳防回退同步。
- **端上离线拍照 Vision OCR**：支持 `VisionKit` 连续拍书页与相册导入，结合离线词库自动修复行尾断词连字符；原图像素在端上识别后立即释放，绝不上传。

### 4. 零依赖 OAuth 2.1 远程 MCP 服务端

- **纯 Node.js 原生内置模块 + `node:sqlite`**：零第三方 `npm` 依赖，轻量透明、易于审计。
- **网页一键点按授权**：完整实现 Streamable HTTP MCP、动态客户端注册（RFC 7591）、OAuth 2.1 + PKCE 与 `/console` 授权管理台，同时保留本地 `mcp/server.mjs` stdio 兼容桥。
- **默认安全加固**：单人实例主账号锁定与公网/容器首启默认防抢注口令（支持自定义 `READ_SETUP_TOKEN` 或自动打印一次性 `arsetup_...`）、AES-256-GCM 语音密钥加密库、DNS 绑定防 SSRF、严格 `read` / `ingest` 权限隔离与异步音轨并发去重。

---

## 快速开始（自托管服务端 + MCP）

> **只需单机离线使用 iOS 客户端？** 直接跳至 **[构建 iOS / iPadOS 客户端](#构建-ios--ipados-客户端)**。

### 1. Docker Compose 一键部署（内置 Node 24 + FFmpeg）

```bash
git clone https://github.com/ymolic/any-read.git
cd any-read

# 默认监听 127.0.0.1:9620，数据持久化在命名卷 anyread-data
# 可选：通过 READ_TRUSTED_PROXIES=127.0.0.1,172.16.0.0/12 限定可信反向代理 IP 或 CIDR 网段
READ_PUBLIC_ORIGIN=https://read.example.com READ_TRUST_PROXY=1 docker compose up -d

curl http://127.0.0.1:9620/read/v1/health
```

使用 Caddy 或 Nginx 配置 HTTPS 反向代理（服务端原生同时兼容 `/v1/*` 与 `/read/v1/*`）：

```caddyfile
read.example.com {
    reverse_proxy 127.0.0.1:9620
}
```

<details>
<summary>Node.js 裸机运行（不使用 Docker）</summary>

需要 **Node.js >= 22.13**（推荐 **Node.js 24 LTS**）及可选的 `ffmpeg`：

```bash
cd server
cp .env.example .env && chmod 600 .env
npm start   # 或直接执行: node --env-file=.env server.mjs
```
</details>

### 2. 初始化主账号与连接 AI Agent

1. 通过 `docker compose logs anyread-server`（或终端启动日志）复制首次初始化口令 `arsetup_...`（若已配置 `READ_SETUP_TOKEN` 则使用自定义口令），随后在浏览器打开 `https://read.example.com/console` 或在 iOS App「设置 → Any Read 账号」填入 `https://read.example.com/v1` 完成唯一主账号初始化。
2. 在 Claude、Cursor、Codex 或 ChatGPT 中添加远程 MCP 地址并在浏览器点击 **「允许访问」**：
   ```text
   https://read.example.com/mcp
   ```
3. 可选：将 [`skill/anyread-ingest/SKILL.md`](skill/anyread-ingest/SKILL.md) 挂载给 Agent，获得最佳字幕分段、双语润色与短语标注效果。

---

## 构建 iOS / iPadOS 客户端

### macOS + Xcode（通过 XcodeGen）

```bash
brew install xcodegen
cd ios && xcodegen generate
open AnyRead.xcodeproj
```

在 Xcode 中为 **`AnyRead`** 与 **`AnyReadWidgetExtension`** 配置你的 Apple **Team**。真机自定义签名与桌面小组件数据共享已通过 `ios/AnyRead.entitlements` 与 `ios/WidgetExtension/AnyReadWidget.entitlements` 统一参数化：只需在 `ios/project.yml` 或 `xcodebuild` 参数中指定 `ANYREAD_BUNDLE_ID_BASE=com.yourname.anyread`（自动联动主包、`.widget` 扩展及 `ANYREAD_APP_GROUP_ID=group.com.yourname.anyread`），并在 Apple Developer 后台为两个 App ID 勾选同名 App Group 即可。

### Linux / WSL / macOS 命令行（通过 `xtool`）

```bash
cd ios
# 可选：修改 ios/xtool.yml 中的 bundleID（Keychain 与本地存储自动跟随运行时 Bundle ID；
# xtool 仅打包主应用以兼容免费个人签名与无显式 App Group 的通配符描述文件）
xtool dev build -c release
python3 ../scripts/package-ipa.py
```

---

## MCP 工具列表

| 工具名 | 用途说明 |
|---|---|
| `anyread_check_access` | 检查授权范围、默认署名与云端语音就绪状态（`asr_ready` / `tts_ready` / `ffmpeg_available`） |
| `anyread_get_upload_spec` | 读取完整入库 JSON 契约、CEFR 分级标准与音轨决策流 |
| `anyread_list_articles` | 检索已有文章，防止重复上传 |
| `anyread_get_article` | 读取单篇完整段落、对齐时间戳与进行中的 `audio_job` 进度 |
| `anyread_upload_article` | 严格校验并按 `external_id` 幂等创建/更新双语精读文章 |
| `anyread_transcribe_media` | 无字幕视频/音频链接经 `ffmpeg` 抽轨 + Whisper/Nova-3 转写并暂存 `staged_audio_id` |
| `anyread_attach_article_audio` | 从 `staged_audio_id`、远程 `media_url` 或本地 `file_path` 绑定 `original` 原声精听音轨 |
| `anyread_synthesize_article_audio` | 调用 Deepgram `Aura-2` 并发合成 + `350ms` 气口拼接 + 词级对齐拟真音轨 |
| `anyread_get_audio_job` | 轮询后台长文/长视频异步音轨任务进度 |

本地 stdio 模式见 [`mcp/README.md`](mcp/README.md)，端上隐私安全诊断规范见 [`docs/DIAGNOSTICS.md`](docs/DIAGNOSTICS.md)。

---

## 目录结构与测试门禁

```text
any-read/
├── ios/                  # Swift 6 原生 iOS & iPadOS 客户端（SwiftPM / XcodeGen / xtool）
├── server/               # Node 24 + node:sqlite 同步、OAuth 2.1、远程 MCP 与语音后端
├── mcp/                  # 零依赖本地 stdio MCP 兼容桥
├── skill/anyread-ingest/ # AI Agent 字幕清洗、分段与短语标注技能规范
├── dict/                 # ECDICT 离线 SQLite 词库裁剪构建脚本
└── tests/                # 开源卫生扫描 + Swift 6 单测 + Node/MCP 端到端测试
```

```bash
# 运行全量验证门禁（Python 3 + Node 22/24 + Swift 6 + FFmpeg）
python3 tests/run-tests.py
```

---

## 安全与许可证

- **安全策略**：威胁边界、同源凭据守卫与防 SSRF 机制详见 [`SECURITY.md`](SECURITY.md)。
- **第三方声明**：内置离线词典裁剪自 [`skywind3000/ECDICT`](https://github.com/skywind3000/ECDICT)（MIT），详见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。
- **开源许可**：[MIT License](LICENSE)。

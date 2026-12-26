---
name: anyread-ingest
description: Clean, structure, annotate, and upload English video subtitles (Douyin, YouTube, Bilibili, podcasts, or articles) into the user's personal Any Read iOS/iPadOS reader via the `anyread-mcp` MCP server. Activate whenever the user asks to send/upload/save English subtitles, transcripts, or reading material to Any Read.
---

# Any Read 字幕与英文材料入库技能

当你（Claude Code、Cursor、Codex、ChatGPT 或其他支持 MCP 的 Agent）收到用户的英文视频字幕（抖音、YouTube、B站、播客）或英文阅读材料，需要导入到 **Any Read** 时，**必须严格按以下 5 步执行**，确保每一篇上传到阅读器的文章在 App 端都能直接实现「完整元数据 + 词/短语/句/段四层点查」。

---

## 第 1 步：确认接入与权限

1. 检查当前会话已挂载 `anyread-mcp`（推荐 Remote Streamable HTTP MCP：`https://<your-domain>/mcp`，首次由用户在浏览器点击「允许访问」完成 OAuth 2.1 授权）提供的工具（`anyread_check_access`、`anyread_upload_article`、`anyread_list_articles`、`anyread_get_upload_spec`）。
2. 如为本会话首次上传或遇到授权报错，先调用 `anyread_check_access()` 核对连通性、权限（需包含 `ingest`）与默认署名。
3. **凭据安全红线**：OAuth 令牌与兼容模式静态 Key 均由宿主托管，**绝不得**要求用户在聊天中粘贴明文 Token，也不得将凭据写入文章正文或日志。

---

## 第 2 步：补齐强制元数据（缺一不可）

调用 `anyread_upload_article` 前，必须明确整理出以下字段：

| 字段 | 必填 | 规范与取值要求 |
|---|---|---|
| `title` | **必填** | 准确、精炼的英文主标题（如原视频仅有中文标题，翻译为地道英文主标题并把原标题放进 `title_zh`） |
| `title_zh` | 推荐 | 自然中文副标题 |
| `source_platform` | **必填** | 严格枚举：`douyin` / `youtube` / `bilibili` / `tiktok` / `podcast` / `web` / `book` / `photo` / `manual` |
| `source_author` | **必填** | 博主 / 频道 / 作者名；确实无法从上下文获取时显式填写 `"Unknown"`，禁止留空 |
| `source_url` | 推荐 | 原视频或原文 `https://...` 链接 |
| `published_at` | **必填** | 原内容发布日期/时间，格式 `YYYY-MM-DD` 或完整 ISO-8601（若原视频未知发布日，使用用户提供的日期或当日 `YYYY-MM-DD` 并在 `summary` 说明） |
| `submitted_by` | **必填** | 显式标注本次上传的 Agent / 提交人标识（例如 `"claude"`、`"codex"`、`"cursor"`、`"reader"`） |
| `summary` | 推荐 | 1–2 句中文导读，概括视频核心观点 |
| `cefr_level` | 推荐 | 估算语言难度：`A1` / `A2` / `B1` / `B2` / `C1` / `C2` |
| `tags` | 推荐 | 2–5 个简洁主题标签（小写无 `#`，如 `["douyin", "ai", "spoken-english"]`） |
| `external_id` | 推荐 | 幂等去重键（如 `douyin:<video_id>`、`youtube:<video_id>`），再次修正重传时自动原位更新、不产生重复条目（未携带 `audio_url` 时服务端自动保留已有音轨） |
| `audio_url` | 可选 | 播客等永久音频直链（`http://` 或 `https://` MP3/M4A 链接）；无永久直链时省略即可 |
| `duration_sec` | 可选 | 原视频/音频时长（秒） |

---

## 第 3 步：字幕清洗与结构化加工（决定阅读手感的灵魂）

抖音 / YouTube 语音转写（ASR）原始字幕往往存在**缺少标点、碎句断行、大小写混乱**问题。**禁止直接把一坨未断句的碎片字幕丢进 `raw_text`！** 请务必加工为结构化 `paragraphs`：

1. **自然分句与分段**：
   - 修复缺失的句号、问号、逗号与专有名词大写；
   - 将被时间轴硬切碎的半句合并回完整英文句子；
   - 按语义逻辑组织段落，每段 **2–5 句**，读起来像杂志专栏一样舒服；
   - **保留原汁原味的口语表达**（如 `gonna`、`kind of`、`at the end of the day`），只修明显的语音识别错词，不强行改写成书面语。
2. **附带整句意译 `zh`（推荐）**：
   - 为每句提供自然流畅的中文意译 `zh`（可选同时提供整段 `zh` 概括），让用户在 App 里开启「双语模式」或点选句子时零等待秒出译文。
3. **精准标注地道短语 `phrases`（强烈推荐）**：
   - 每句挑选 **0–3 个**最值得学习的地道短语、动词搭配或习语（如 `boil down to`、`strip away`、`take it with a grain of salt`）；
   - **`phrases[i].text` 必须是 `sentence.text` 中精确出现的连续子串**（区分拼写，不自行改时态），并附上贴合当前语境的 `zh` 与简短 `note`。
4. **保留时间轴（如有）**：若源字幕是 SRT/VTT，顺手保留 `start_ms` 和 `end_ms`，为未来音轨跟读预留。

---

## 第 4 步：查重、上传文章与生成精听音轨（不进相册直通闭环）

1. 若不确定是否已导入过同一视频，可先调用 `anyread_list_articles({ q: "<关键词>", platform: "..." })`。
2. **若用户直接给的是无字幕视频链接**：
   - 先调用 `anyread_transcribe_media({ media_url, referer? })`（若你已在本地用 `yt-dlp` 等拉下视频/音频文件，可传 `file_path`（仅本地 stdio 模式）或在远程模式下传 `media_base64`），拿到转写原文与 `staged_audio_id`；
   - 按第 2–3 步整理结构化 `paragraphs`、翻译 `zh`、标注 `phrases` 后调用 `anyread_upload_article` 获取 `article_id`；
   - 立即调用 `anyread_attach_article_audio({ article_id, staged_audio_id })`，**免二次下载、免二次 ASR 扣额**绑定 `original` 原声精听音轨与毫秒级句子时间轴。
3. **若视频链接已有现成字幕**：
   - 先调用 `anyread_upload_article` 获取 `article_id`；
   - 再调用 `anyread_attach_article_audio({ article_id, media_url })`（或 `file_path`（仅本地 stdio 模式） / `media_base64`）抽轨压缩并完成词级时间轴对齐。
4. **若输入是网页文章、外刊、电子书或用户希望生成纯净播音级拟真朗读**：
   - 调用 `anyread_upload_article` 获取 `article_id` 后，调用 `anyread_synthesize_article_audio({ article_id, voice_id? })`（默认 `aura-2-thalia-en`），一键生成全端共享的 Deepgram Aura-2 拟真神经音轨与词级时间轴。
5. **长文 / 长视频异步进度续查（防超时与重复扣费）**：
   - `anyread_synthesize_article_audio` 与 `anyread_attach_article_audio` 默认等待约 25 秒：短/中篇直接返回 `status: "completed"`；长篇（如 2,000+ 词）超过 25 秒会干净返回 `status: "in_progress"`、`job_id` 与分块进度，服务端自动在后台继续完成且同文章严格去重不重复扣费。
   - 收到 `in_progress` 后，直接调用 `anyread_get_audio_job({ job_id, article_id })` 等待直至 `status: "completed"`（每次等待约 15 秒，通常 1–2 次即可完成）；若调用 `anyread_get_article` 查看状态，也可从返回中的 `audio_job` 字段确认是否仍在后台合成，**切勿误判失败**。
6. 若返回校验错误（`isError: true`），根据返回的字段错误清单逐项补全并重试一次；若提示服务端尚未配置 Groq/Deepgram 密钥，提醒用户在 iOS App「设置 → 语音与音轨」开启「同步语音密钥至当前服务端」并保存，或前往自托管服务端的 `/console` 网页控制台填写。

---

## 第 5 步：简洁回报结果

上传成功后，向用户回报：
- **标题**（英 + 中）
- **来源 / 作者 / 发布时间 / 提交人**
- **文章 ID 与动作**（新建 `created` / 原位更新 `updated`）
- **音轨状态**（`original` 原声抽轨已对齐 / `deepgram_tts` 拟真音轨已合成 / `external` 播客直链 / 纯文本）
- **统计**（段落数、句子数、词数、预标注短语数、音轨时长）
- 若有 `warnings`，一并透明告知。

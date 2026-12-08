# Any Read MCP 接入指南（Remote OAuth 2.1 网页点按授权）

## 1. 推荐方式：Remote Streamable HTTP MCP + 网页点击「允许访问」（零手工签 Token）

Any Read 服务端原生内置标准 **MCP Streamable HTTP** 与 **OAuth 2.1 + PKCE + Dynamic Client Registration（RFC 9728 / RFC 8414 / RFC 7591）**，与其他主流远程 MCP（Cloudflare / Linear / Notion / GitHub）完全一致：

- **Remote MCP URL**：`https://read.example.com/mcp`（将 `read.example.com` 替换为你的自托管域名）
- **Web 授权管理台**：`https://read.example.com/console`

### 接入步骤（Claude / Cursor / Codex / ChatGPT 等支持远程 MCP 的客户端）

1. 在 Agent 客户端添加远程 MCP 服务器，只需填写 URL：`https://read.example.com/mcp`。
2. 首次连接时，客户端自动完成 OAuth 发现与动态注册，并弹出你的浏览器进入 Any Read 授权页。
3. 确认请求的 Agent 名称、权限（`read` / `ingest`）与默认署名（如 `claude`），点击 **「允许访问」** 即可自动回传授权。
4. 随时可打开 `https://read.example.com/console` 查看每个 Agent 的最近活跃时间，或一键吊销权限。

> **关于 iPhone / iPad 客户端**：日常登录无需手动管理 Token。直接在 Any Read App「设置 → Any Read 账号」填入 `https://read.example.com/v1` 并用你的用户名与密码登录（公网首次初始化主账号时输入一次服务端启动日志中的 `Setup Token` 或 `READ_SETUP_TOKEN`），即与网页授权共用同一主账号。

---

## 2. 兼容方式：仅支持本地 stdio / 静态 Key 的 Agent

若个别客户端暂不支持远程 MCP OAuth，可在网页控制台 `https://read.example.com/console` 折叠区一键生成静态 Key，通过环境变量注入本地 `mcp/server.mjs`（绝不写入代码库或工具参数）：

```json
{
  "mcpServers": {
    "anyread": {
      "command": "node",
      "args": ["/path/to/any-read/mcp/server.mjs"],
      "env": {
        "ANYREAD_API_URL": "https://read.example.com/v1",
        "ANYREAD_ACCESS_TOKEN": "<从网页控制台生成的 Key>",
        "ANYREAD_SUBMITTED_BY": "claude"
      }
    }
  }
}
```

## 3. 暴露的 MCP 工具与内置规范

- `anyread_check_access`：检查连通性、授权身份、权限范围、默认署名以及云端语音能力状态（`asr_ready` / `tts_ready` / `ffmpeg_available`）
- `anyread_get_upload_spec`：读取完整字段定义、排版规范与音轨决策流（亦作为 MCP Resource `anyread://spec/ingest-contract` 与 Prompt `prepare_video_subtitle_for_anyread` 自动暴露）
- `anyread_upload_article`：按严格 schema 校验并幂等上传/更新结构化英文字幕文章（支持可选播客永久直链 `audio_url`）
- `anyread_list_articles`：检索已有文章防止重复上传
- `anyread_get_article`：读取单篇文章完整结构与对齐时间戳
- `anyread_transcribe_media`：**无字幕视频/音频链接抽轨与词级转写**（`ffmpeg` 自动剥离画面压制单声道 `.m4a` + Groq Whisper / Deepgram Nova-3 转写，返回原文与 30 分钟有效的 `staged_audio_id`）
- `anyread_attach_article_audio`：**原声抽轨与词级时间轴对齐**（支持直接传远程视频/音频流 `media_url`、stdio 本地文件 `file_path`、`media_base64` 或复用 `staged_audio_id` 零二次下载/扣额秒级绑定 `original` 原声精听音轨）
- `anyread_synthesize_article_audio`：**拟真神经新轨合成**（服务端按 `<= 1,800` 字符自然句段分块调用 Deepgram `Aura-2` TTS + `350ms` 自然气口拼接 `.m4a` + Groq/Deepgram 词级精准对齐，一键生成全端共享的 `deepgram_tts` 拟真精听音轨）
- `anyread_get_audio_job`：**长文/长视频异步音轨任务进度轮询**（超过 25s 有界等待自动转后台继续执行，同文章并发自动去重防重扣费）

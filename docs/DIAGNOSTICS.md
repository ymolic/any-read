# 统一诊断日志接入与全链路埋点目录

本 App 接入内嵌零依赖诊断组件 **AnyDiagnostics 1.0.0**（位于 `ios/Vendor/AnyDiagnostics`，受 `UPSTREAM.json` SHA-256 哈希快照锁保护，业务侧不直接修改该目录）。默认仅在设备本地循环记录 7 天结构化脱敏日志（不主动连接任何外部服务器）；仅当自托管构建在 `Info.plist` 中显式配置 `AnyDiagnosticsEndpointURL` 且登录同源服务端时，才按需批量上报。

## 核心契约与隐私不变量

1. **统一调用入口**：使用 `AppDiagnostics.logger.log(level, module:event:traceId:fields:)`；`AnyReadApp.init()` 先加载持久化账号偏好，再调用 `AppDiagnostics.lifecycle.start()`，确保冷启动日志直接落入当前登录账号 `scope`（而非 `guest`）。
2. **Trace 串联**：单次业务动作由 `AppDiagnostics.newTraceId()` 生成小写 UUID，跨 UI、Store、网络请求与后台持久化全程透传：
   - **登录与首轮同步**：`auth.login_started` → `api.request_succeeded(auth_login)` → `auth.login_success` → `sync.started(post_login)` → `api.request_succeeded(articles_list/vocab_list)` → `sync.completed`
   - **阅读会话**：`reader.session_opened` → `sync.article_detail_loaded` → `reader.phrase_cache_ready` → `reader.selection_activated` / `reader.index_jump` → `reader.session_closed`
   - **查词与语境译文**：`lookup.quick_resolved` / `lookup.detail_opened` → `translate.started`（若走 AI 快译则继续串联 `llm.request_started` → `llm.request_completed`）→ `translate.succeeded` → `sync.annotation_push_failed`（若异常）
   - **流式 AI 精讲 / OCR 精校**：`llm.request_started(purpose)` → 单次聚合 `llm.request_completed`（含首包延迟 `first_chunk_ms`、总耗时 `elapsed_ms`、分块计数 `chunk_count`、回退标记 `non_stream_fallback`，严禁逐 token 刷盘）→ 自动同步生词本 `vocab.updated`
   - **端上离线拍照 OCR 入库**：`library.ocr_started` → `library.ocr_succeeded`（仅记录页数 `page_count`、识别行数 `line_count`、字符数 `char_count` 与耗时 `elapsed_ms`，严禁记录原始像素或识别正文）→ 可选 `llm.request_started(ocr_polish)` → `library.import_succeeded`
   - **跨文章生词联动与 FSRS 复习**：`dict.lemma_index_loaded` → `dict.vocab_surface_expanded`（后台异步预构建屈折词形 O(1) 哈希表）→ `vocab.encounter_added` / `vocab.encounter_jumped` → `vocab.fsrs_rated`（记录档位 `rating`、新状态 `next_state`、记忆稳定性 `stability_x10`、预估间隔 `scheduled_days_x10`）→ `vocab.widget_snapshot_synced`
   - **原声精听与拟真神经音轨**：
     - **原声抽轨与对齐**：`speech.pipeline_started(bind_original)` → `speech.audio_extracted`（记录 `audio_bytes`、`duration_sec`、`speech_grade`，不记录本地临时路径）→ `speech.asr_started`（Groq 优先，超限或异常触发 `speech.asr_fallback_triggered` 无缝切 Deepgram `nova-3`）→ `speech.asr_succeeded` → `speech.alignment_completed`（`matched_words`、`matched_pct`）→ `api.request_succeeded(article_audio_put / article_timestamps_patch)` → `speech.pipeline_succeeded`
     - **拟真神经 TTS 合成**：`speech.pipeline_started(generate_tts)` → `speech.tts_started`（记录 `voice`、`chunk_count`、`char_count`，严禁记录正文文本）→ `speech.tts_succeeded` → `speech.asr_started` / `speech.alignment_completed` → `speech.pipeline_succeeded`
     - **精听播放与离线缓存**：`speech.track_started`（`cache_hit` / `speech.cache_downloaded` / `speech.cache_evicted`）→ `speech.track_sentence_jumped` / `speech.speed_cycled` / `speech.loop_toggled` → `speech.track_completed` / `speech.track_stopped`（`0.05s` 时间轴刷新完全静默，绝不产生高频日志或阻塞主线程）
   - **端内 OTA 升级**：`update.check_started` → `update.check_evaluated` → `update.install_triggered` → `update.system_open_result` → `update.handoff_state`（退桌面及 `Darwin.exit(0)` 前主动 `flush()` 封口分片）
3. **零敏感数据与防误脱敏**：
   - 严禁记录凭据、完整 URL（含私有 `ota-slug` 或查询参数）、文章正文/标题、搜索词、提示词、生成内容或原始 `localizedDescription`。
   - 端点统一通过 `AppDiagnostics.endpointKind(_:)` 映射为静态类别（如 `loopback`、`lan_local`、`deepl_free`、`deepl_pro`、`openai_official`、`deepseek_official`、`groq`、`deepgram`、`custom_https` 等）；Keychain 项通过 `AppDiagnostics.keychainCategory(for:)` 归类为 `server_session`、`translator`、`llm_provider`、`speech_groq`、`speech_deepgram`。
   - 文章与词条引用统一通过 `AppDiagnostics.shortRef(_:)` 折叠为 `<16` 字符单向短摘要（如 `ref_8f3a19c2`），模型与预设标识经 `AppDiagnostics.safeLabel(_:)` 限制在 `<28` 字符，避免触发 `DiagnosticPrivacy` 32 字符长串脱敏。
   - 字段键名严禁包含 `token`、`secret`、`password`、`cookie`、`authorization`、`api_key`、`credential`、`body`、`prompt`、`content`、`email`、`phone`（由 `tests/run-tests.py` 静态 + Swift 6 运行时双重强校验）。

## 模块与核心事件速查

| Module | 关键事件 | 主要结构化字段 |
|---|---|---|
| `app` | `launch`, `foreground`, `background`, `tab_selected`, `deep_link_opened` | `os_version`, `device_class`, `tab`, `route` |
| `store` | `loaded`, `endpoint_migrated`, `disk_read_failed`, `disk_write_failed` | `article_count`, `remote_article_count`, `vocab_count`, `has_session`, `endpoint_kind`, `target`, `elapsed_ms` |
| `dict` | `opened`, `open_failed`, `phrase_index_loaded`, `lemma_index_loaded`, `vocab_surface_expanded`, `quick_lookup` | `entries`, `lemmas`, `phrases`, `phrase_count`, `lemma_pairs`, `root_count`, `vocab_count`, `surface_count`, `hit`, `is_phrase`, `elapsed_ms` |
| `keychain` | `saved`, `deleted`, `load_failed`, `save_failed`, `delete_failed` | `target_kind`, `os_status`, `used_fallback` |
| `auth` | `login_started`, `login_success`, `login_failed`, `logout_started`, `logout_completed`, `remote_logout_failed` | `mode`, `endpoint_kind`, `error_domain`, `error_code`, `http_status`, `elapsed_ms` |
| `api` | `request_succeeded`, `request_failed`, `request_cancelled` | `route`, `method`, `endpoint_kind`, `http_status`, `req_bytes`, `resp_bytes`, `url_error_code`, `elapsed_ms` |
| `sync` | `started`, `completed`, `failed`, `auth_expired`, `coalesced_inflight`, `skipped_no_session`, `article_detail_loaded`, `article_detail_failed`, `progress_push_failed`, `annotation_push_failed`, `vocab_push_failed` | `trigger`, `remote_articles`, `remote_vocab`, `preserved_details`, `article_ref`, `para_count`, `elapsed_ms` |
| `library` | `import_started`, `import_succeeded`, `import_failed`, `ocr_started`, `ocr_succeeded`, `ocr_failed`, `ocr_cancelled`, `article_deleted`, `article_starred_toggled`, `filter_changed` | `article_ref`, `mode`, `source`, `platform`, `page_count`, `line_count`, `char_count`, `raw_chars`, `para_count`, `word_count`, `filter`, `elapsed_ms` |
| `reader` | `session_opened`, `phrase_cache_ready`, `selection_activated`, `index_jump`, `resume_jumped`, `bilingual_toggled`, `mark_completed`, `mark_unread`, `study_sheet_exported`, `anchor_resolved_retry`, `anchor_resolve_exhausted`, `session_closed` | `article_ref`, `para_count`, `phrase_count`, `vocab_count`, `ai_note_count`, `scope`, `para_index`, `target_index`, `dwell_ms`, `progress_pct`, `lookup_count` |
| `lookup` | `quick_resolved`, `detail_opened`, `span_adjusted`, `translation_cache_hit`, `ai_cache_hit`, `ai_provider_missing`, `system_dict_opened`, `kb_markdown_copied` | `article_ref`, `scope`, `dict_hit`, `lemma_hit`, `source`, `action`, `word_span`, `focus_mode` |
| `translate` | `started`, `succeeded`, `failed`, `cancelled`, `connectivity_test_started`, `connectivity_test_succeeded`, `connectivity_test_failed`, `deepl_usage_checked`, `deepl_usage_failed` | `engine`, `endpoint_kind`, `input_chars`, `output_chars`, `has_context`, `used_pct`, `elapsed_ms` |
| `llm` | `request_started`, `request_completed`, `request_failed`, `request_cancelled`, `models_fetched`, `models_fetch_failed`, `models_suggested_static` | `purpose`, `preset`, `protocol`, `model`, `endpoint_kind`, `first_chunk_ms`, `chunk_count`, `output_chars`, `non_stream_fallback`, `elapsed_ms` |
| `speech` | `single_started`, `queue_started`, `queue_paused`, `queue_resumed`, `queue_completed`, `queue_stopped`, `track_started`, `track_paused`, `track_resumed`, `track_completed`, `track_stopped`, `track_sentence_jumped`, `track_failed`, `speed_cycled`, `loop_toggled`, `voice_preview_played`, `pipeline_started`, `pipeline_succeeded`, `pipeline_failed`, `pipeline_cancelled`, `audio_extracted`, `asr_started`, `asr_fallback_triggered`, `asr_succeeded`, `asr_failed`, `tts_started`, `tts_succeeded`, `tts_failed`, `alignment_completed`, `cache_downloaded`, `cache_evicted`, `cache_cleared`, `audio_session_failed` | `mode`, `source`, `engine`, `voice`, `accent`, `rate_x100`, `speed_x100`, `enabled`, `cache_hit`, `audio_bytes`, `duration_sec`, `chunk_count`, `char_count`, `word_count`, `matched_words`, `matched_pct`, `evicted_count`, `freed_bytes`, `elapsed_ms` |
| `vocab` | `saved`, `updated`, `deleted`, `status_updated`, `encounter_added`, `encounter_jumped`, `fsrs_rated`, `widget_snapshot_synced`, `detail_opened`, `note_edited`, `markdown_exported`, `review_started`, `review_mode_changed`, `review_rated`, `review_completed`, `review_restarted` | `item_ref`, `article_ref`, `item_type`, `status`, `mode`, `rating`, `prev_state`, `next_state`, `stability_x10`, `scheduled_days_x10`, `encounter_count`, `due_count`, `new_count`, `streak_days`, `elapsed_ms` |
| `settings` | `server_probed`, `server_probe_failed`, `theme_changed`, `typography_updated`, `primary_translator_changed`, `translator_saved`, `translator_auth_cleared`, `active_llm_changed`, `llm_saved`, `llm_auth_cleared`, `llm_provider_added`, `llm_provider_removed`, `speech_config_saved`, `speech_auth_saved`, `speech_auth_cleared`, `speech_connectivity_tested`, `speech_cloud_synced`, `speech_cloud_sync_failed`, `mcp_action` | `endpoint_kind`, `initialized`, `engine`, `preset`, `protocol`, `model`, `voice`, `priority`, `auth_configured`, `groq_ready`, `deepgram_ready`, `asr_ready`, `tts_ready`, `ffmpeg_ready`, `ok`, `theme`, `font_size` |
| `update` | `check_started`, `check_skipped_dev_bundle`, `check_evaluated`, `check_failed`, `banner_dismissed`, `install_triggered`, `install_rejected`, `system_open_result`, `handoff_state`, `handoff_exit` | `manual`, `local_build`, `remote_build`, `min_required_build`, `decision`, `target_version`, `target_build`, `forced`, `opened`, `state` |

## 本地与自托管排查说明

1. **端上直接查看与导出**：在 iOS / iPadOS App 内前往「设置 → 诊断与日志」，可直接查看最近结构化事件、调整最低日志级别或导出脱敏 JSONL 分片用于问题复盘。
2. **自定义同源收集器（可选）**：若自托管环境部署了兼容 `POST /diagnostics/v1/batches` 的接收端，可在构建时向 `ios/Info.plist` 注入 `AnyDiagnosticsEndpointURL`（必须为 `https://` 且与用户登录的 `serverBaseURL` 同源，客户端才会附带鉴权头上传）。

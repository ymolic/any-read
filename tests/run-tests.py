#!/usr/bin/env python3
"""Offline verification gate for Any Read (dictionary + static checks + diagnostics contract + Swift 6 + server/MCP tests)."""
from pathlib import Path
import hashlib
import json
import os
import plistlib
import re
import sqlite3
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
DB_PATH = ROOT / "ios" / "Sources" / "any_read_ios" / "Resources" / "ecdict_core.sqlite"
SWIFT_DIR = ROOT / "ios" / "Sources" / "any_read_ios"
VENDOR_DIR = ROOT / "ios" / "Vendor" / "AnyDiagnostics"


def check_dictionary() -> None:
    assert DB_PATH.is_file(), f"Missing bundled dictionary: {DB_PATH}"
    expected_sqlite_sha = "e3dcb952605d1b903db485a4619712bc374613eebead6b23f0753ff8dca4b393"
    expected_commit = "39cfb9672c0906b63569e0453c2e6abfb9ab182a"
    expected_csv_sha = "d1ecbdf9ee2b920afb6f430ca6b6bb9f559588cf0dff86e04bd255f9390843cc"
    actual_sqlite_sha = hashlib.sha256(DB_PATH.read_bytes()).hexdigest()
    assert actual_sqlite_sha == expected_sqlite_sha, (
        f"Bundled ecdict_core.sqlite SHA-256 mismatch: expected {expected_sqlite_sha}, got {actual_sqlite_sha}"
    )

    builder_src = (ROOT / "dict" / "build_ecdict.py").read_text(encoding="utf-8")
    notices_src = (ROOT / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
    for token in (expected_commit, expected_csv_sha, expected_sqlite_sha):
        assert token in builder_src, f"Missing pinned ECDICT digest/commit {token} in dict/build_ecdict.py"
        assert token in notices_src, f"Missing pinned ECDICT digest/commit {token} in THIRD_PARTY_NOTICES.md"

    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    freelist = conn.execute("PRAGMA freelist_count").fetchone()[0]
    assert freelist == 0, f"Expected VACUUMed dictionary with freelist_count == 0, got {freelist}"
    meta = dict(conn.execute("SELECT key, value FROM meta").fetchall())
    entries = int(meta.get("entries_count", "0"))
    lemmas = int(meta.get("lemmas_count", "0"))
    phrases = int(meta.get("phrases_count", "0"))
    assert entries > 100_000, f"Unexpectedly small entries_count: {entries}"
    assert lemmas > 40_000, f"Unexpectedly small lemmas_count: {lemmas}"
    assert phrases >= 20_000, f"Unexpectedly small phrases_count: {phrases}"

    # Verify exact lookup, lemma lookup, and phrase lookup
    row_word = conn.execute("SELECT phonetic, translation FROM entries WHERE word = 'agency'").fetchone()
    assert row_word and row_word[1], "Expected 'agency' in entries"

    row_lemma = conn.execute("SELECT base_word, form_type FROM lemmas WHERE inflected = 'went'").fetchone()
    assert row_lemma and row_lemma[0] == "go" and row_lemma[1] == "p", f"Expected went -> (go, p), got {row_lemma}"
    row_went = conn.execute("SELECT translation, collins, oxford, tag FROM entries WHERE word = 'went'").fetchone()
    row_go = conn.execute("SELECT translation, definition, collins, oxford, tag FROM entries WHERE word = 'go'").fetchone()
    assert row_went and "过去式" in row_went[0] and row_went[1] == 0, f"Expected stub entry for went, got {row_went}"
    assert row_go and row_go[2] >= 5 and row_go[3] == 1 and "gk" in row_go[4], f"Expected rich base entry for go, got {row_go}"

    row_boils_lemma = conn.execute("SELECT base_word, form_type FROM lemmas WHERE inflected = 'boils'").fetchone()
    row_boil = conn.execute("SELECT collins, oxford, tag FROM entries WHERE word = 'boil'").fetchone()
    assert row_boils_lemma == ("boil", "3") and row_boil and row_boil[0] >= 3 and row_boil[1] == 1

    # Verify QuickDictionarySheet starter chips resolve 100% cleanly in bundled SQLite
    for starter_word in ("resonate", "slight"):
        hit = conn.execute("SELECT translation, definition FROM entries WHERE word = ?", (starter_word,)).fetchone()
        assert hit and hit[0] and hit[1], f"Starter chip '{starter_word}' missing in entries: {hit}"
    for starter_phrase in ("boil down to", "rule of thumb"):
        hit = conn.execute("SELECT translation, definition FROM phrases WHERE phrase = ?", (starter_phrase,)).fetchone()
        assert hit and hit[0] and hit[1], f"Starter phrase chip '{starter_phrase}' missing in phrases: {hit}"

    row_phrase = conn.execute("SELECT translation FROM phrases WHERE phrase = 'at the end of the day'").fetchone()
    assert row_phrase and "归根结底" in row_phrase[0], f"Expected curated phrase hit, got {row_phrase}"

    row_phrase2 = conn.execute("SELECT translation FROM phrases WHERE phrase = 'boil down to'").fetchone()
    assert row_phrase2 and row_phrase2[0], f"Expected 'boil down to' in phrases"

    # Verify hyphenated compound components ("high" + "agency") & pipeline ordering before nlLemmatize
    row_high = conn.execute("SELECT phonetic, translation, definition FROM entries WHERE word = 'high'").fetchone()
    row_agency = conn.execute("SELECT phonetic, translation, definition FROM entries WHERE word = 'agency'").fetchone()
    assert row_high and row_agency, "Expected 'high' and 'agency' component entries in SQLite"
    dict_src = (SWIFT_DIR / "Core" / "LocalDictionaryEngine.swift").read_text(encoding="utf-8")
    idx_compound = dict_src.find("resolveHyphenatedCompoundLocked(db: db, cleaned: cleaned")
    idx_nl = dict_src.find("nlLemmatize(cleaned)")
    assert 0 < idx_compound < idx_nl, (
        "resolveHyphenatedCompoundLocked must run BEFORE nlLemmatize(cleaned) so NLTagger cannot split 'high-agency' -> 'high'!"
    )
    assert "tokenRange == fullRange" in dict_src, "nlLemmatize must guard tokenRange == fullRange"

    conn.close()
    print(f"[PASS] Offline ECDICT SQLite verified: {entries:,} entries, {lemmas:,} lemmas, {phrases:,} phrases")


def check_vendor_diagnostics_integrity() -> None:
    upstream_file = VENDOR_DIR / "UPSTREAM.json"
    assert upstream_file.is_file(), f"Missing AnyDiagnostics UPSTREAM.json: {upstream_file}"
    assert (VENDOR_DIR / "LICENSE").is_file(), "Missing AnyDiagnostics LICENSE file"
    manifest = json.loads(upstream_file.read_text(encoding="utf-8"))
    assert manifest.get("component") == "AnyDiagnostics", f"Unexpected component: {manifest}"
    assert manifest.get("license") == "MIT", f"Expected MIT license in UPSTREAM.json: {manifest}"
    files = manifest.get("files", {})
    assert "LICENSE" in files and len(files) >= 8, "Expected LICENSE & full AnyDiagnostics file manifest"
    for rel_path, expected_sha in files.items():
        fpath = VENDOR_DIR / rel_path
        assert fpath.is_file(), f"Missing vendored file: {fpath}"
        actual_sha = hashlib.sha256(fpath.read_bytes()).hexdigest()
        assert actual_sha == expected_sha, f"Tampered vendored file {rel_path}: expected {expected_sha}, got {actual_sha}"
    print(f"[PASS] AnyDiagnostics v{manifest.get('version')} vendor snapshot SHA-256 verified ({len(files)} files)")


def check_swift_static_hygiene() -> None:
    swift_files = sorted(SWIFT_DIR.rglob("*.swift"))
    assert len(swift_files) >= 12, f"Expected >= 12 Swift files, found {len(swift_files)}"
    secret_re = re.compile(r'(sk-[A-Za-z0-9]{20,}|AIza[0-9A-Za-z\-_]{30,}|ar_[A-Za-z0-9_-]{30,})')
    sensitive_key_re = re.compile(
        r"(?i)token|secret|password|passwd|cookie|authorization|api.?key|credential|body|prompt|content|email|phone"
    )
    ascii_label_re = re.compile(r"^[A-Za-z0-9._-]{1,64}$")

    log_call_re = re.compile(r"AppDiagnostics\.logger\.log\s*\((.*?)\n\s*\)", re.DOTALL)
    module_re = re.compile(r'module:\s*"([^"]*)"')
    event_re = re.compile(r'event:\s*"([^"]*)"')
    field_key_re = re.compile(r'"([A-Za-z0-9_.-]+)"\s*:\s*\.(?:string|integer|number|bool)\b')

    total_log_calls = 0
    seen_modules: set[str] = set()
    seen_field_keys: set[str] = set()

    for f in swift_files:
        text = f.read_text(encoding="utf-8")
        assert not secret_re.search(text), f"Potential hardcoded credential in {f}"

        calls = text.count("AppDiagnostics.logger.log(")
        total_log_calls += calls

        for m in module_re.finditer(text):
            mod = m.group(1)
            assert ascii_label_re.match(mod), f"Invalid non-ASCII or malformed module '{mod}' in {f.name}"
            seen_modules.add(mod)

        for m in event_re.finditer(text):
            ev = m.group(1)
            assert ascii_label_re.match(ev), f"Invalid non-ASCII or malformed event '{ev}' in {f.name}"

        for m in field_key_re.finditer(text):
            key = m.group(1)
            assert ascii_label_re.match(key), f"Invalid diagnostic field key '{key}' in {f.name}"
            assert not sensitive_key_re.search(key), (
                f"Diagnostic field key '{key}' in {f.name} matches DiagnosticPrivacy.sensitive and would be silently dropped!"
            )
            seen_field_keys.add(key)

        for block_match in log_call_re.finditer(text):
            snippet = block_match.group(1)
            assert "localizedDescription" not in snippet, (
                f"Raw localizedDescription must never be passed into AppDiagnostics.logger.log in {f.name}"
            )
            keys_in_call = field_key_re.findall(snippet)
            assert len(keys_in_call) <= 16, (
                f"Diagnostic log call in {f.name} has {len(keys_in_call)} fields (> 16 limit)"
            )

    expected_modules = {
        "app", "auth", "keychain", "dict", "store", "api", "sync",
        "library", "reader", "lookup", "translate", "llm", "speech",
        "vocab", "settings", "update",
    }
    missing_modules = expected_modules - seen_modules
    assert not missing_modules, f"Missing expected diagnostic modules: {sorted(missing_modules)}"
    assert total_log_calls >= 50, f"Expected comprehensive logging (>= 50 call sites), found {total_log_calls}"

    reader_src = (SWIFT_DIR / "Views" / "ReaderView.swift").read_text(encoding="utf-8")
    assert "activeSelection!" not in reader_src, "ReaderView must never force-unwrap activeSelection!"
    app_theme_src = (SWIFT_DIR / "Core" / "AppTheme.swift").read_text(encoding="utf-8")
    assert "canImport(FoundationModels)" in app_theme_src, "AppTheme glassEffect must guard canImport(FoundationModels)"
    for svc_name, min_delegates in [
        ("LLMExplainService.swift", 1),
        ("TranslationService.swift", 1),
        ("SpeechAudioServices.swift", 3),
    ]:
        svc_src = (SWIFT_DIR / "Services" / svc_name).read_text(encoding="utf-8")
        assert svc_src.count("SameOriginAPIRedirectDelegate()") >= min_delegates, (
            f"{svc_name} must attach SameOriginAPIRedirectDelegate() to all URLSessions"
        )

    print(
        f"[PASS] Static hygiene & diagnostics contract verified across {len(swift_files)} Swift files "
        f"({total_log_calls} log sites, {len(seen_modules)} modules, {len(seen_field_keys)} privacy-safe field keys)"
    )


def check_app_update_policy() -> None:
    policy_swift = (SWIFT_DIR / "Core" / "AppUpdatePolicy.swift").read_text(encoding="utf-8")
    test_swift = """
let entry10 = OTAAppVersionEntry(
    appKey: "anyread",
    bundleId: "app.anyread.ios",
    title: "Any Read",
    version: "0.3.7",
    build: 12,
    minRequiredBuild: 11,
    force: false,
    notes: "精读体验与诊断日志升级",
    bytes: 12_454_328,
    plistURL: "https://ota.example.com/__ota/0123456789abcdef01234567/anyread.plist",
    installURL: "itms-services://?action=download-manifest&url=https://ota.example.com/__ota/0123456789abcdef01234567/anyread.plist"
)
let manifest = OTAVersionsManifest(apps: ["anyread": entry10])
assert(AppUpdatePolicy.evaluate(manifest: manifest, appKey: "anyread", bundleId: "app.anyread.ios", localBuild: 12, dismissedBuild: 0) == .upToDate)
assert(AppUpdatePolicy.evaluate(manifest: manifest, appKey: "anyread", bundleId: "app.anyread.ios", localBuild: 10, dismissedBuild: 12) == .forcedUpdate(entry: entry10))
assert(AppUpdatePolicy.evaluate(manifest: manifest, appKey: "anyread", bundleId: "app.anyread.ios", localBuild: 11, dismissedBuild: 11) == .optionalUpdate(entry: entry10, shouldShowTopBanner: true))
assert(AppUpdatePolicy.evaluate(manifest: manifest, appKey: "anyread", bundleId: "app.anyread.ios", localBuild: 11, dismissedBuild: 12) == .optionalUpdate(entry: entry10, shouldShowTopBanner: false))
print("[PASS] Swift 6 AppUpdatePolicy tests passed")
"""
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=policy_swift + "\n" + test_swift, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"AppUpdatePolicy Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def check_app_diagnostics_swift6() -> None:
    models_swift = (VENDOR_DIR / "Sources" / "AnyDiagnostics" / "Models.swift").read_text(encoding="utf-8")
    diag_swift = (VENDOR_DIR / "Sources" / "AnyDiagnostics" / "Diagnostics.swift").read_text(encoding="utf-8")
    app_diag_swift = (SWIFT_DIR / "Core" / "AppDiagnostics.swift").read_text(encoding="utf-8").replace(
        "import AnyDiagnostics", ""
    )
    test_swift = """
struct MockServiceError: StructuredDiagnosticError {
    let diagnosticDomain = "llm"
    let diagnosticCode = "http_429"
    let diagnosticHTTPStatus: Int? = 429
}

let trace = AppDiagnostics.newTraceId()
assert(UUID(uuidString: trace) != nil, "Expected valid UUID traceId")
assert(trace == trace.lowercased(), "Expected lowercased UUID traceId")

// shortRef must never exceed 16 chars and must never be redacted by DiagnosticPrivacy
let refRemote = AppDiagnostics.shortRef("550e8400-e29b-41d4-a716-446655440000")
let refLocal = AppDiagnostics.shortRef("local_1234567890abcdef")
let refDemo = AppDiagnostics.shortRef("local_demo_douyin_01")
assert(refRemote.hasPrefix("ref_") && refRemote.count == 12)
assert(refLocal.hasPrefix("loc_") && refLocal.count == 12)
assert(refDemo == "starter_demo")
assert(DiagnosticPrivacy.text(refRemote) == refRemote, "shortRef must not trigger 32-char redaction")
assert(AppDiagnostics.shortRef("550e8400-e29b-41d4-a716-446655440000") == refRemote, "shortRef must be deterministic")

// endpointKind must classify origins cleanly without ever leaking URLs, paths, or query secrets
assert(AppDiagnostics.endpointKind("https://read.example.com/v1?key=sk-secret123456") == "custom_https")
assert(AppDiagnostics.endpointKind("http://192.168.1.20:9620/v1") == "lan_local")
assert(AppDiagnostics.endpointKind("https://api-free.deepl.com/v2/translate") == "deepl_free")
assert(AppDiagnostics.endpointKind("https://api.deepl.com/v2/translate") == "deepl_pro")
assert(AppDiagnostics.endpointKind("https://api.groq.com/openai/v1/audio/transcriptions") == "groq")
assert(AppDiagnostics.endpointKind("https://api.deepgram.com/v1/speak?model=aura-2-thalia-en") == "deepgram")
assert(AppDiagnostics.endpointKind("http://127.0.0.1:1188/translate") == "loopback")
assert(AppDiagnostics.endpointKind("https://relay.example.org/v1/chat/completions?token=abc") == "custom_https")
assert(AppDiagnostics.endpointKind("not a url") == "invalid")
assert(AppDiagnostics.keychainCategory(for: "speech_key_groq") == "speech_groq")
assert(AppDiagnostics.keychainCategory(for: "speech_key_deepgram") == "speech_deepgram")
assert(AppDiagnostics.keychainCategory(for: "anyread_server_access_token") == "server_session")
assert(AppDiagnostics.keychainCategory(for: "anyread_server_access_token::0123456789abcdef0123456789abcdef") == "server_session")

// safeLabel must cap long identifiers strictly < 32 chars and scrub accidental URLs
let longModel = AppDiagnostics.safeLabel("custom_ultra_long_model_identifier_exceeding_thirty_two_chars_v2")
assert(longModel.count == 28)
assert(DiagnosticPrivacy.text(longModel) == longModel, "safeLabel must never trigger [redacted]")
assert(AppDiagnostics.safeLabel("https://api.openai.com/v1/models") == "openai_official")

// errorFields must classify structured, URLSession, and cancellation errors without leaking messages
let timeoutFields = AppDiagnostics.errorFields(URLError(.timedOut), extra: ["route": .string("articles_list"), "elapsed_ms": .integer(18002)])
let sanitizedTimeout = DiagnosticPrivacy.fields(timeoutFields)
assert(sanitizedTimeout.count == timeoutFields.count, "No error field keys may be dropped by DiagnosticPrivacy")
assert(sanitizedTimeout["error_domain"] == .string("url_session"))
assert(sanitizedTimeout["error_code"] == .string("timed_out"))
assert(sanitizedTimeout["http_status"] == nil)

let rateLimitFields = DiagnosticPrivacy.fields(AppDiagnostics.errorFields(MockServiceError()))
assert(rateLimitFields["error_domain"] == .string("llm"))
assert(rateLimitFields["error_code"] == .string("http_429"))
assert(rateLimitFields["http_status"] == .integer(429))

assert(AppDiagnostics.isCancellation(CancellationError()) == true)
assert(AppDiagnostics.isCancellation(URLError(.cancelled)) == true)
assert(AppDiagnostics.isCancellation(URLError(.offline)) == false)

print("[PASS] Swift 6 AppDiagnostics privacy, trace & error classification tests passed")
"""
    test_swift = test_swift.replace("URLError(.offline)", "URLError(.notConnectedToInternet)")
    combined = "\n".join([models_swift, diag_swift, app_diag_swift, test_swift])
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=combined, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"AppDiagnostics Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def check_fsrs_vocab_and_widget_swift6() -> None:
    fsrs_swift = (SWIFT_DIR / "Core" / "FSRSEngine.swift").read_text(encoding="utf-8")
    origin_guard_swift = (SWIFT_DIR / "Core" / "ServerOriginGuard.swift").read_text(encoding="utf-8")
    models_raw = (SWIFT_DIR / "Core" / "Models.swift").read_text(encoding="utf-8")
    models_core = models_raw.split("public enum LookupScope:")[0].replace("import CoreGraphics", "")
    widget_swift = (SWIFT_DIR / "Core" / "WidgetSnapshotStore.swift").read_text(encoding="utf-8")
    store_swift = (SWIFT_DIR / "Services" / "ReadLibraryStore.swift").read_text(encoding="utf-8")

    m_prefs = re.search(
        r"(public struct ReaderPreferences: Codable, Equatable, Sendable \{.*?\n\})",
        store_swift,
        re.DOTALL,
    )
    assert m_prefs, "Could not locate ReaderPreferences in ReadLibraryStore.swift"

    app_theme_stub = """
public enum ReaderColorTheme: String, Codable, CaseIterable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"
}
public enum SpeechAccent: String, Codable, CaseIterable, Sendable {
    case us = "en-US"
    case uk = "en-GB"
}
public enum TranslationEngineKind: String, Codable, CaseIterable, Sendable {
    case deepl = "deepl"
    case openai = "openai"
}
public enum AppTheme {
    public static func platformLabel(_ platform: String) -> String {
        switch platform.lowercased() {
        case "douyin": return "抖音"
        case "youtube": return "YouTube"
        case "photo": return "拍照"
        case "book": return "书籍"
        default: return platform
        }
    }
    public static func displayAuthor(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty || t.lowercased() == "unknown") ? nil : t
    }
}
"""
    test_swift = r'''
let t0: Int64 = 1_760_000_000_000
let dayMS: Int64 = 86_400_000

// 1. FSRS-5 exact power-law retrievability: R(t = S) == 0.90
let rAtS = FSRSEngine.retrievability(state: .review, stability: 12.5, lastReviewedAt: t0, at: t0 + Int64(12.5 * Double(dayMS)))
assert(abs(rAtS - 0.90) < 0.0001, "Expected R(t=S) == 0.90, got \(rAtS)")
assert(FSRSEngine.retrievability(state: .new, stability: 0, lastReviewedAt: nil, at: t0) == 0.0)

// 2. Monotonic 4-grade scheduling on new card: Again < Hard < Good < Easy
let card0 = VocabItem(
    id: "v_resonate",
    term: "resonate",
    phonetic: "ˈrezəneɪt",
    meaning: "v. 引起共鸣；产生回响",
    contextSentence: "Ideas that resonate stay effortless to recall.",
    sourceArticleId: "art_1",
    sourceTitle: "Deep Work Notes",
    sourcePlatform: "youtube",
    sourceAuthor: "Cal",
    paragraphIndex: 2,
    createdAt: t0,
    updatedAt: t0
)
assert(card0.fsrsState == .new && card0.encounters.count == 1)
assert(card0.encounters[0].paragraphIndex == 2)

let previews0 = FSRSEngine.previewAllRatings(for: card0, at: t0)
let pAgain = previews0[.again]!
let pHard = previews0[.hard]!
let pGood = previews0[.good]!
let pEasy = previews0[.easy]!
assert(pAgain.dueAt < pHard.dueAt && pHard.dueAt < pGood.dueAt && pGood.dueAt < pEasy.dueAt, "Expected monotonic intervals")
assert(pAgain.intervalPreview == "10分")
assert(pGood.state == .review)

// 3. Multi-step progression to mastered & lapse recovery
var (card1, _) = FSRSEngine.apply(rating: .easy, to: card0, at: t0)
let t1 = card1.dueAt + dayMS
var (card2, _) = FSRSEngine.apply(rating: .good, to: card1, at: t1)
assert(card2.status == .mastered && card2.stability >= 21.0, "Expected high-stability review card to derive .mastered")

let prevStab = card2.stability
let (lapsedCard, lapseOutcome) = FSRSEngine.apply(rating: .again, to: card2, at: card2.dueAt + 5 * dayMS)
assert(lapseOutcome.state == .relearning)
assert(lapsedCard.lapses == 1)
assert(lapsedCard.stability < prevStab, "Forgetting must drop stability")
assert(lapsedCard.status == .learning)

// 4. Legacy pre-v0.4.0 JSON lossless migration + multi-encounter dedup & Markdown export
let legacyJSON = """
{
  "id": "legacy_1",
  "term": "boil down to",
  "normalized_term": "boil down to",
  "item_type": "phrase",
  "phonetic": "",
  "meaning": "归结为；核心在于",
  "ai_note": "常用于总结核心本质。",
  "status": "mastered",
  "context_sentence": "It all boils down to daily habits.",
  "source_article_id": "art_douyin_1",
  "source_title": "Commute English",
  "source_platform": "douyin",
  "source_author": "Alex",
  "review_count": 5,
  "created_at": 1760000000000,
  "updated_at": 1760086400000
}
""".data(using: .utf8)!
var migratedItem = try JSONDecoder().decode(VocabItem.self, from: legacyJSON)
assert(migratedItem.encounters.count == 1)
assert(migratedItem.encounters[0].articleId == "art_douyin_1")
assert(migratedItem.fsrsState == .review && migratedItem.stability >= 28.0 && migratedItem.status == .mastered)

// Duplicate sentence in same article enriches paragraphIndex without duplicating encounter count
let dupAdded = migratedItem.addOrMergeEncounter(VocabEncounter(
    articleId: "art_douyin_1",
    articleTitle: "Commute English",
    sourcePlatform: "douyin",
    sourceAuthor: "Alex",
    sentence: "It all boils down to daily habits.",
    paragraphIndex: 1
))
assert(dupAdded == false && migratedItem.encounters.count == 1 && migratedItem.encounters[0].paragraphIndex == 1)

// Distinct second article appends cleanly
let secondAdded = migratedItem.addOrMergeEncounter(VocabEncounter(
    articleId: "art_photo_2",
    articleTitle: "Scanned Chapter 3",
    sourcePlatform: "photo",
    sourceAuthor: "Unknown",
    sentence: "Strategy boils down to choosing what not to do.",
    paragraphIndex: 4
))
assert(secondAdded == true && migratedItem.encounters.count == 2)
let md = migratedItem.toKnowledgeBaseMarkdown()
assert(md.contains("Contexts / 跨文章原句 (2)"), "Expected multi-encounter Markdown section, got:\n\(md)")
assert(md.contains("抖音 · Alex · Commute English"))
assert(md.contains("拍照 · Scanned Chapter 3"))

// 5. Urgency review queue + streak + Widget snapshot + DeepLink parsing
let queueNow = card2.dueAt + 30 * dayMS
let urgentQueue = FSRSEngine.buildReviewQueue(from: [migratedItem, card0, lapsedCard], at: queueNow)
assert(urgentQueue.first?.id == lapsedCard.id, "Lowest retrievability overdue card must lead queue")
assert(FSRSEngine.computeStreakDays(checkInDates: ["2026-11-26", "2026-11-27", "2026-11-28"], today: "2026-11-28") == 3)
assert(FSRSEngine.computeStreakDays(checkInDates: ["2026-11-25"], today: "2026-11-28") == 0)

let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("anyread_widget_test_\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: tmpDir) }
let snap = WidgetSnapshotStore.buildSnapshot(vocabItems: [migratedItem, card0, lapsedCard], streakDays: 4, nowMs: queueNow)
let writeRes = WidgetSnapshotStore.writeSnapshot(snap, fallbackDirectory: tmpDir)
assert(writeRes.wroteFallback == true)
let readBack = WidgetSnapshotStore.readSnapshot(fallbackDirectory: tmpDir)
assert(readBack == snap && readBack?.streakDays == 4 && readBack?.newCount == 1)

assert(AnyReadDeepLink.parse(URL(string: "anyread://review")!) == .startReview)
assert(AnyReadDeepLink.parse(URL(string: "anyread://vocab/v_resonate")!) == .openVocabDetail(id: "v_resonate"))
assert(AnyReadDeepLink.parse(URL(string: "anyread://scan")!) == .openScanner)
assert(AnyReadDeepLink.parse(URL(string: "https://read.example.com")!) == nil)

// 6. Cloze Production maskedHeadwordHint & ReaderPreferences backward-compatible JSON decoding
assert(FSRSEngine.maskedHeadwordHint(for: "boil down to") == "b___ d___ t_")
assert(FSRSEngine.maskedHeadwordHint(for: "slight") == "s_____")
assert(FSRSEngine.maskedHeadwordHint(for: "high-agency") == "h___-a_____")
assert(FSRSEngine.maskedHeadwordHint(for: "rule of thumb") == "r___ o_ t____")
assert(FSRSEngine.maskedHeadwordHint(for: "don't") == "d__'_")

let defaultPrefs = ReaderPreferences()
assert(defaultPrefs.serverBaseURL == "", "Open-source default serverBaseURL must be empty (offline-first)")
assert(defaultPrefs.activeLLMProviderId == "openai", "Open-source default LLM provider must be neutral")

let legacyPrefsJSON = """
{
  "serverBaseURL": "  https://read.example.com/v1  ",
  "fontSize": 20.0,
  "showBilingualDefault": true
}
""".data(using: .utf8)!
let decodedLegacyPrefs = try JSONDecoder().decode(ReaderPreferences.self, from: legacyPrefsJSON)
assert(decodedLegacyPrefs.reviewRecallMode == "recognition", "Legacy prefs must default reviewRecallMode to recognition")
assert(decodedLegacyPrefs.serverBaseURL == "https://read.example.com/v1")
assert(decodedLegacyPrefs.activeLLMProviderId == "openai")
assert(decodedLegacyPrefs.fontSize == 20.0 && decodedLegacyPrefs.showBilingualDefault == true)
assert(decodedLegacyPrefs.dismissedStarterArticleIds.isEmpty, "Legacy prefs must default dismissedStarterArticleIds to empty")

var clozePrefs = ReaderPreferences()
clozePrefs.reviewRecallMode = ReviewRecallMode.clozeProduction.rawValue
clozePrefs.dismissedStarterArticleIds = ["local_demo_douyin_01"]
let encodedClozePrefs = try JSONEncoder().encode(clozePrefs)
let roundTripClozePrefs = try JSONDecoder().decode(ReaderPreferences.self, from: encodedClozePrefs)
assert(roundTripClozePrefs.reviewRecallMode == "clozeProduction")
assert(roundTripClozePrefs.dismissedStarterArticleIds == ["local_demo_douyin_01"])
assert(ReviewRecallMode(storedValue: roundTripClozePrefs.reviewRecallMode) == .clozeProduction)
assert(ReviewRecallMode(storedValue: "cloze") == .clozeProduction)
assert(ReviewRecallMode(storedValue: "unknown_future_mode") == .recognition)

// 7. ReadArticle.buildStudySheetMarkdown deterministic study digest export
let digestArticle = ReadArticle(
    id: "art_study_01",
    title: "How Small Daily Habits Compound",
    titleZh: "微小的日常习惯如何产生复利",
    sourcePlatform: "youtube",
    sourceAuthor: "Study Author",
    publishedAt: "2026-11-28",
    submittedBy: "alex",
    summary: "本文探讨可持续专注习惯背后的低阻力原则。",
    cefrLevel: "B2",
    paragraphs: [
        ArticleParagraph(
            id: "p0",
            index: 0,
            zh: "归根结底在于每天微小的投入。",
            sentences: [
                ArticleSentence(id: "s0", index: 0, text: "It all boils down to one simple rule of thumb.", zh: "一切归根结底是一条简单的经验法则。")
            ]
        ),
        ArticleParagraph(
            id: "p1",
            index: 1,
            zh: "能引起共鸣的想法更容易记住。",
            sentences: [
                ArticleSentence(id: "s1", index: 0, text: "Ideas that resonate stay effortless to recall.", zh: "能引起共鸣的想法毫不费力就能记起。")
            ]
        ),
    ],
    annotations: [
        ReadAnnotation(
            articleId: "art_study_01",
            scopeType: "phrase",
            rangeKey: "p0_s0_ph:boils_down_to",
            kind: "ai_explain",
            engineId: "openai",
            sourceText: "boils down to",
            resultText: "在这里强调剥离表象后剩下的唯一核心。"
        ),
        ReadAnnotation(
            articleId: "art_study_01",
            scopeType: "sentence",
            rangeKey: "p0_s0",
            kind: "translation",
            engineId: "deepl",
            sourceText: "It all boils down to one simple rule of thumb.",
            resultText: "一切归根结底是一条简单的经验法则。"
        ),
    ],
    wordCount: 17,
    sentenceCount: 2
)
let studyMatches: [ArticleStudyVocabMatch] = [
    ArticleStudyVocabMatch(
        item: migratedItem,
        paragraphIndex: 0,
        matchedSentence: "It all boils down to one simple rule of thumb.",
        isCrossArticleReencounter: false
    ),
    ArticleStudyVocabMatch(
        item: card0,
        paragraphIndex: 1,
        matchedSentence: "Ideas that resonate stay effortless to recall.",
        isCrossArticleReencounter: true
    ),
]
let studyMD = ReadArticle.buildStudySheetMarkdown(article: digestArticle, vocabMatches: studyMatches)
assert(studyMD == digestArticle.toStudySheetMarkdown(vocabMatches: studyMatches))
assert(studyMD.contains("# How Small Daily Habits Compound"))
assert(studyMD.contains("> 微小的日常习惯如何产生复利"))
assert(studyMD.contains("- **来源**：YouTube · Study Author · 2026-11-28 · B2 · 17 词"))
assert(studyMD.contains("## 核心导读\n本文探讨可持续专注习惯背后的低阻力原则。"))
assert(studyMD.contains("## 重点生词与表达 (2)"))
assert(studyMD.contains("- **boil down to** (P01) — 归结为；核心在于"))
assert(studyMD.contains("- **resonate** /ˈrezəneɪt/ (P02) · `跨篇重逢` — v. 引起共鸣；产生回响"))
assert(studyMD.contains("  > Ideas that resonate stay effortless to recall."))
assert(studyMD.contains("## AI 语境精讲摘录 (1)"))
assert(studyMD.contains("### boils down to\n在这里强调剥离表象后剩下的唯一核心。"))
assert(!studyMD.contains("deepl"), "Plain sentence translations must not pollute AI explain digest")

print("[PASS] Swift 6 FSRS-5 math, legacy migration, multi-encounter linkage, cloze hint, prefs & study digest tests passed")
'''
    merge = store_swift.split("    public static func mergeVocabPair", 1)[1].split("    private static func mergeVocabLists", 1)[0]
    player = (SWIFT_DIR / "Core" / "AudioTrackPlayer.swift").read_text(encoding="utf-8")
    auth = player.split("    nonisolated static func audioBearer", 1)[1].split("    public nonisolated static func resolveRemoteAudioURL", 1)[0]
    regression = r'''enum Probe {
    public static func mergeVocabPair''' + merge + "    nonisolated static func audioBearer" + auth + r'''
}
var recentEncounter = card0
recentEncounter.lastReviewedAt = t0
recentEncounter.updatedAt = t0 + 2000
var recentReview = card0
recentReview.updatedAt = t0 + 1000
recentReview.lastReviewedAt = t0 + 1000
recentReview.reps = 3
recentReview.dueAt = t0 + 14 * dayMS
let merged = Probe.mergeVocabPair(local: recentEncounter, remote: recentReview)
assert(merged.lastReviewedAt == recentReview.lastReviewedAt && merged.dueAt == recentReview.dueAt && merged.reps == 3)
var cached = digestArticle
let legacyKey = cached.audioCacheKey
cached.audioRevision = 1
let firstKey = cached.audioCacheKey
cached.audioRevision = 2
assert(legacyKey != firstKey && firstKey != cached.audioCacheKey)
let base = "https://reader.example/v1"
let path = "/v1/articles/abcd/audio"
for origin in ["https://podcast.example", "http://reader.example", "https://reader.example:444"] {
    assert(Probe.audioBearer(for: URL(string: origin + path)!, articleId: "abcd", serverBaseURL: base, token: "test") == "")
}
assert(Probe.audioBearer(for: URL(string: "https://reader.example" + path)!, articleId: "abcd", serverBaseURL: base, token: "test") == "test")
assert(Probe.audioBearer(for: URL(string: "https://reader.example/other")!, articleId: "abcd", serverBaseURL: base, token: "test") == "")

// Round 1 regressions: FSRS 04:00 AM study-day rollover, empty aiNote clear, and .new reset preservation
var calComps = DateComponents()
calComps.year = 2026
calComps.month = 12
calComps.day = 26
calComps.hour = 23
calComps.minute = 30
calComps.second = 0
let lateNightDate = Calendar.current.date(from: calComps)!
let lateNightMs = Int64(lateNightDate.timeIntervalSince1970 * 1000)
let (nextDayCard, nextDayOutcome) = FSRSEngine.apply(rating: .hard, to: card0, at: lateNightMs)
assert(nextDayOutcome.scheduledDays == 1.0, "Expected 1-day interval on .hard for new card")
var nextMorningComps = calComps
nextMorningComps.day = 27
nextMorningComps.hour = 8
nextMorningComps.minute = 0
let nextMorningMs = Int64(Calendar.current.date(from: nextMorningComps)!.timeIntervalSince1970 * 1000)
assert(nextDayCard.dueAt <= nextMorningMs, "1-day card reviewed at 23:30 must be due by 08:00 next morning without 24h midnight creep!")

// Round 2 FSRS regressions: 01:30 AM post-midnight review must NOT become due 2.5h later at 04:00 AM,
// 03:55 AM must maintain strict Again < Hard < Good < Easy monotonicity, and next-morning scheduled .review uses recallStability!
var postMidnightComps = calComps
postMidnightComps.day = 27
postMidnightComps.hour = 1
postMidnightComps.minute = 30
let postMidnightMs = Int64(Calendar.current.date(from: postMidnightComps)!.timeIntervalSince1970 * 1000)
let oneDayFromPostMidnight = FSRSEngine.alignedStudyDayDueAt(days: 1, from: postMidnightMs)
assert(oneDayFromPostMidnight - postMidnightMs >= 20 * 3_600_000,
       "1-day card reviewed at 01:30 AM must schedule for next morning (>=24h), not 2.5h later!")

var preFourAMComps = calComps
preFourAMComps.day = 27
preFourAMComps.hour = 3
preFourAMComps.minute = 55
let preFourAMMs = Int64(Calendar.current.date(from: preFourAMComps)!.timeIntervalSince1970 * 1000)
let p355 = FSRSEngine.previewAllRatings(for: card0, at: preFourAMMs)
assert(p355[.again]!.dueAt < p355[.hard]!.dueAt && p355[.hard]!.dueAt < p355[.good]!.dueAt && p355[.good]!.dueAt < p355[.easy]!.dueAt,
       "03:55 AM rating previews must stay strictly monotonic!")

assert(FSRSEngine.hasCrossedStudyDayBoundary(lastReviewedAt: lateNightMs, nowMs: nextMorningMs) == true)
assert(FSRSEngine.hasCrossedStudyDayBoundary(lastReviewedAt: postMidnightMs, nowMs: preFourAMMs) == false)
var oneDayReviewCard = card0
oneDayReviewCard.fsrsState = .review
oneDayReviewCard.stability = 1.0
oneDayReviewCard.difficulty = 5.0
oneDayReviewCard.reps = 1
oneDayReviewCard.scheduledDays = 1.0
oneDayReviewCard.lastReviewedAt = lateNightMs
oneDayReviewCard.dueAt = FSRSEngine.alignedStudyDayDueAt(days: 1, from: lateNightMs)
let (afterNextMorningGood, nextMorningGoodOut) = FSRSEngine.apply(rating: .good, to: oneDayReviewCard, at: nextMorningMs)
assert(afterNextMorningGood.stability > 1.5 && nextMorningGoodOut.scheduledDays >= 2.0,
       "Scheduled next-morning .review card must use long-term recallStability, got S=\(afterNextMorningGood.stability), days=\(nextMorningGoodOut.scheduledDays)")

var remoteWithNote = card2
let baseRevTs = max(remoteWithNote.updatedAt, remoteWithNote.lastReviewedAt ?? t0)
remoteWithNote.aiNote = "旧笔记"
remoteWithNote.updatedAt = baseRevTs
var localClearedNote = remoteWithNote
localClearedNote.aiNote = ""
localClearedNote.updatedAt = baseRevTs + 5000
let mergedCleared = Probe.mergeVocabPair(local: localClearedNote, remote: remoteWithNote)
assert(mergedCleared.aiNote == "", "Newer intentional empty aiNote clear must not resurrect stale remote note!")

var localResetNew = remoteWithNote
localResetNew.status = .new
localResetNew.fsrsState = .new
localResetNew.reps = 0
localResetNew.lapses = 0
localResetNew.stability = 0
localResetNew.lastReviewedAt = nil
localResetNew.updatedAt = baseRevTs + 12000
let mergedResetNew = Probe.mergeVocabPair(local: localResetNew, remote: remoteWithNote)
assert(mergedResetNew.fsrsState == .new && mergedResetNew.reps == 0 && mergedResetNew.status == .new,
       "Explicit reset to .new with newer updatedAt must override older mastered remote state!")

var staleResetAttempt = localResetNew
staleResetAttempt.updatedAt = t0 + 100
let mergedStaleReset = Probe.mergeVocabPair(local: staleResetAttempt, remote: remoteWithNote)
assert(mergedStaleReset.fsrsState == .review && mergedStaleReset.status == .mastered,
       "Older .new state must never clobber a newer remote FSRS review!")
'''
    combined = "\n".join([app_theme_stub, fsrs_swift, origin_guard_swift, models_core, m_prefs.group(1), widget_swift, test_swift, regression])
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=combined, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"FSRS/Vocab/Widget Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def check_ocr_and_inflection_swift6() -> None:
    ocr_swift = (SWIFT_DIR / "Core" / "OCRTextPostProcessor.swift").read_text(encoding="utf-8")
    dict_swift = (SWIFT_DIR / "Core" / "LocalDictionaryEngine.swift").read_text(encoding="utf-8")
    lookup_swift = (SWIFT_DIR / "Reader" / "LookupFloatingSheet.swift").read_text(encoding="utf-8")
    store_swift = (SWIFT_DIR / "Services" / "ReadLibraryStore.swift").read_text(encoding="utf-8")
    reader_swift = (SWIFT_DIR / "Views" / "ReaderView.swift").read_text(encoding="utf-8")
    speech_swift = (SWIFT_DIR / "Core" / "SpeechService.swift").read_text(encoding="utf-8")

    m_speech_guard = re.search(
        r"(public struct SpeechUtteranceCallbackGuard: Equatable, Sendable \{.*?\n\})",
        speech_swift,
        re.DOTALL,
    )
    assert m_speech_guard, "Could not locate SpeechUtteranceCallbackGuard in SpeechService.swift"
    assert speech_swift.count("let targetID = ObjectIdentifier(utterance)") >= 2, (
        "SpeechService didFinish and didCancel must capture ObjectIdentifier(utterance) synchronously before Task hop"
    )

    m_entry = re.search(
        r"(public struct LocalDictEntry: Equatable, Sendable \{.*?\n\})",
        dict_swift,
        re.DOTALL,
    )
    assert m_entry, "Could not locate LocalDictEntry in LocalDictionaryEngine.swift"

    m_inf = re.search(
        r"(private static let wordTokenRegex:.*?public static func regularCandidateStems.*?\n    \})",
        dict_swift,
        re.DOTALL,
    )
    assert m_inf, "Could not locate wordTokenRegex / regularWordInflections / regularCandidateStems in LocalDictionaryEngine.swift"

    m_stub_pos = re.search(
        r"(public static func formatEnglishDefinitions.*?public static func stripRedundantInflectionCrossRefs.*?\n    \})",
        dict_swift,
        re.DOTALL,
    )
    assert m_stub_pos, "Could not locate formatEnglishDefinitions / stub helpers in LocalDictionaryEngine.swift"

    m_compound = re.search(
        r"(public static func synthesizeHyphenatedCompound.*?private static func conciseComponentGloss.*?\n    \})",
        dict_swift,
        re.DOTALL,
    )
    assert m_compound, "Could not locate synthesizeHyphenatedCompound in LocalDictionaryEngine.swift"

    m_dedup = re.search(
        r"(public nonisolated static func wholeTermRegexPattern.*?\n    \}|public static func cleanRedundantLemmaNote.*?public static func mergePhraseAndDictTranslation.*?\n    \})",
        lookup_swift,
        re.DOTALL,
    )
    m_whole_term = re.search(
        r"(public nonisolated static func wholeTermRegexPattern\(for candidate: String\) -> String\? \{.*?\n    \})",
        lookup_swift,
        re.DOTALL,
    )
    m_dedup_clean = re.search(
        r"(public static func cleanRedundantLemmaNote.*?public static func mergePhraseAndDictTranslation.*?\n    \})",
        lookup_swift,
        re.DOTALL,
    )
    assert m_whole_term and m_dedup_clean, "Could not locate wholeTermRegexPattern or phrase deduplication helpers in LookupFloatingSheet.swift"

    m_prog_fn = re.search(
        r"(public nonisolated static func computeUpdatedReadProgress.*?\n    \})",
        store_swift,
        re.DOTALL,
    )
    assert m_prog_fn, "Could not locate computeUpdatedReadProgress in ReadLibraryStore.swift"

    m_scroll_model = re.search(
        r"(@MainActor\npublic final class ReaderScrollProgressModel \{.*?\n\})",
        reader_swift,
        re.DOTALL,
    )
    assert m_scroll_model, "Could not locate ReaderScrollProgressModel in ReaderView.swift"

    m_popover_x = re.search(
        r"(public nonisolated static func computePopoverHorizontalOffset.*?\n    \})",
        reader_swift,
        re.DOTALL,
    )
    assert m_popover_x, "Could not locate computePopoverHorizontalOffset in ReaderView.swift"

    fsrs_swift = (SWIFT_DIR / "Core" / "FSRSEngine.swift").read_text(encoding="utf-8")
    models_raw = (SWIFT_DIR / "Core" / "Models.swift").read_text(encoding="utf-8")
    models_full = models_raw.replace("import CoreGraphics", "public struct CGRect: Equatable, Sendable { public var x: Double; public var y: Double; public var width: Double; public var height: Double; public static let zero = CGRect(x: 0, y: 0, width: 0, height: 0); public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height } }")
    md_raw = (SWIFT_DIR / "Core" / "MarkdownTextRenderer.swift").read_text(encoding="utf-8")
    md_parser = md_raw.split("// MARK: - Editorial Rich Markdown SwiftUI View")[0].replace("import SwiftUI", "")

    inflection_helpers = (
        f"import Foundation\n"
        f"public enum AppTheme {{\n"
        f"    public static func platformLabel(_ p: String) -> String {{ p }}\n"
        f"    public static func displayAuthor(_ a: String) -> String? {{ a.isEmpty ? nil : a }}\n"
        f"}}\n"
        f"{fsrs_swift}\n"
        f"{models_full}\n"
        f"{md_parser}\n"
        f"{m_entry.group(1)}\n"
        f"public enum LocalDictionaryEngine {{\n{m_inf.group(1)}\n{m_stub_pos.group(1)}\n{m_compound.group(1)}\n}}\n"
        f"public typealias MorphologyProbe = LocalDictionaryEngine\n"
        f"public enum LookupDedupProbe {{\n{m_whole_term.group(1).replace('nonisolated ', '')}\n{m_dedup_clean.group(1)}\n}}\n"
        f"public enum ReadProgressProbe {{\n{m_prog_fn.group(1).replace('nonisolated ', '')}\n}}\n"
        f"public enum ReaderPopoverGeometryProbe {{\n{m_popover_x.group(1).replace('nonisolated ', '')}\n}}\n"
        f"{m_speech_guard.group(1)}\n"
        f"{m_scroll_model.group(1)}"
    )

    test_swift = r'''
let knownWords: Set<String> = [
    "example", "extraordinary", "effortless", "agency", "aware", "first", "flight", "reading"
]

let rawPage1 = """
- 42 -
At the end of the day, high-
agency readers notice ex-
traordinary nuance in ﬁne print.

Think about a simple ex-
ample that makes ﬁrst ﬂight
feel self-
aware and calm — even when a sentence continues across
"""
let rawPage2 = """
Page 43 of 210
a page turn without losing its natural rhythm.

Second paragraph on the next page stays cleanly separated.
43
"""

let cleaned = OCRTextPostProcessor.cleanPlainTextPages([rawPage1, rawPage2], isKnownWord: { knownWords.contains($0) })
let paras = cleaned.components(separatedBy: "\n\n")
assert(paras.count == 3, "Expected 3 clean paragraphs across 2 pages, got \(paras.count):\n\(cleaned)")
assert(paras[0].contains("high-agency readers"), "Compound hyphen must be preserved: \(paras[0])")
assert(paras[0].contains("extraordinary nuance"), "Broken word hyphen must be repaired: \(paras[0])")
assert(paras[0].contains("fine print"), "Ligature ﬁ must be normalized: \(paras[0])")
assert(paras[1].contains("simple example"), "ex-\\nample must repair to example: \(paras[1])")
assert(paras[1].contains("first flight"), "ﬁrst ﬂight ligatures must normalize: \(paras[1])")
assert(paras[1].contains("self-aware"), "self-\\naware compound must preserve hyphen: \(paras[1])")
assert(paras[1].contains("continues across a page turn"), "Cross-page sentence continuation must join cleanly: \(paras[1])")
assert(!cleaned.contains("42") && !cleaned.contains("Page 43"), "Isolated page numbers must be stripped:\n\(cleaned)")

// Spatial bounding-box layout cleanup test
let spatial = OCRTextPostProcessor.cleanPages([[
    OCRRecognizedLine(text: "12", minX: 0.48, maxX: 0.52, topY: 0.03, height: 0.022),
    OCRRecognizedLine(text: "Good tools strip away extra-", minX: 0.10, maxX: 0.88, topY: 0.12, height: 0.028),
    OCRRecognizedLine(text: "ordinary friction.", minX: 0.10, maxX: 0.45, topY: 0.155, height: 0.028),
    OCRRecognizedLine(text: "New paragraph starts after vertical gap.", minX: 0.14, maxX: 0.85, topY: 0.24, height: 0.028),
]], isKnownWord: { knownWords.contains($0) })
assert(spatial == "Good tools strip away extraordinary friction.\n\nNew paragraph starts after vertical gap.", "Unexpected spatial OCR output:\n\(spatial)")

// Morphology & inflection surface-form expansion checks
let resonateForms = MorphologyProbe.regularWordInflections(for: "resonate")
assert(resonateForms.isSuperset(of: ["resonate", "resonates", "resonated", "resonating"]))
let studyForms = MorphologyProbe.regularWordInflections(for: "study")
assert(studyForms.isSuperset(of: ["study", "studies", "studied", "studying"]))
assert(MorphologyProbe.regularCandidateStems(for: "resonated").contains("resonate"))
assert(MorphologyProbe.regularCandidateStems(for: "studies").contains("study"))

// Stub inflection detection, cross-ref cleanup & shared English POS formatting checks
assert(LocalDictionaryEngine.isPureInflectionStub("go的过去式") == true)
assert(LocalDictionaryEngine.isPureInflectionStub("take的过去分词") == true)
assert(LocalDictionaryEngine.isPureInflectionStub("have的过去式和过去分词") == true)
assert(LocalDictionaryEngine.isPureInflectionStub("have的第三人称单数现在式") == true)
assert(LocalDictionaryEngine.isPureInflectionStub("a. 离去的, 死去的, 用完的\ngo的过去分词") == false)
assert(LocalDictionaryEngine.isPureInflectionStub("v. （使）沸腾, 开( boil的第三人称单数 )") == false)
assert(LocalDictionaryEngine.isPureInflectionStub("(a-couple 的过去时) 一对夫妇；夫妻俩") == false)

assert(
    LocalDictionaryEngine.stripRedundantInflectionCrossRefs("v. （使）沸腾, 开( boil的第三人称单数 ); 用开水煮")
        == "v. （使）沸腾, 开; 用开水煮"
)
assert(
    LocalDictionaryEngine.stripRedundantInflectionCrossRefs("a. 离去的, 死去的, 用完的\ngo的过去分词")
        == "a. 离去的, 死去的, 用完的"
)

let formattedDefs = LocalDictionaryEngine.formatEnglishDefinitions(
    "v change location\nn a painful sore\ns. no longer retained\ns vivid\na. widely known\na subtle\nr extremely\nr. very"
)
assert(
    formattedDefs == [
        "v. change location",
        "n. a painful sore",
        "adj. no longer retained",
        "adj. vivid",
        "adj. widely known",
        "adj. subtle",
        "adv. extremely",
        "adv. very",
    ],
    "Unexpected formattedDefs: \(formattedDefs)"
)

// LookupDetailSheet phrase gloss & redundant lemma note deduplication checks
assert(LookupDedupProbe.cleanRedundantLemmaNote("原形 boil down to", hasHeaderLemma: true) == "")
assert(LookupDedupProbe.cleanRedundantLemmaNote("地道习惯用语", hasHeaderLemma: true) == "地道习惯用语")
assert(
    LookupDedupProbe.mergePhraseAndDictTranslation(
        phraseZh: "归结为；核心在于",
        dictTranslation: "归结为；归纳为",
        hasHeaderLemma: true
    ) == "归结为；核心在于；归纳为"
)
assert(
    LookupDedupProbe.mergePhraseAndDictTranslation(
        phraseZh: "归结为；归纳为",
        dictTranslation: "归结为；归纳为",
        hasHeaderLemma: true
    ) == "归结为；归纳为"
)

// Hyphenated compound synthesis check ("high-agency" -> headword "high-agency", NOT "high")
let compHigh = LocalDictEntry(
    query: "high",
    word: "high",
    lemmaOf: nil,
    formLabel: nil,
    phonetic: "hai",
    translation: "n. 高度, 高处\na. 高的, 高级的",
    definition: "n a lofty level or position or degree",
    collins: 5,
    oxford: true,
    tags: ["gk"],
    isPhrase: false
)
let compAgency = LocalDictEntry(
    query: "agency",
    word: "agency",
    lemmaOf: nil,
    formLabel: nil,
    phonetic: "'eidʒәnsi",
    translation: "n. 代理机构, 经销商, 中介",
    definition: "n the state of being in action or exerting power",
    collins: 4,
    oxford: true,
    tags: ["cet4"],
    isPhrase: false
)
let highAgencyHit = LocalDictionaryEngine.synthesizeHyphenatedCompound(
    cleaned: "high-agency",
    query: "high-agency",
    components: [compHigh, compAgency]
)
assert(highAgencyHit != nil && highAgencyHit?.word == "high-agency", "Expected headword 'high-agency', got \(String(describing: highAgencyHit?.word))")
assert(highAgencyHit?.translation.contains("high") == true && highAgencyHit?.translation.contains("agency") == true)
assert(highAgencyHit?.definition.contains("high: n.") == true && highAgencyHit?.definition.contains("agency: n.") == true)

// Monotonic passive progress vs explicit unread reset + ReaderScrollProgressModel sticky unread guard
assert(ReadProgressProbe.computeUpdatedReadProgress(current: 0.45, incoming: 0.20, allowDecrease: false) == 0.45)
assert(ReadProgressProbe.computeUpdatedReadProgress(current: 0.45, incoming: 0.80, allowDecrease: false) == 0.80)
assert(ReadProgressProbe.computeUpdatedReadProgress(current: 1.0, incoming: 0.0, allowDecrease: false) == 1.0)
assert(ReadProgressProbe.computeUpdatedReadProgress(current: 1.0, incoming: 0.0, allowDecrease: true) == 0.0)

MainActor.assumeIsolated {
    let model = ReaderScrollProgressModel()
    var persisted: [(Double, Int)] = []
    model.markCompleted()
    assert(model.latestProgress == 1.0 && model.lastPersistedProgress == 1.0 && !model.manualUnreadOverride)

    model.resetUnread()
    assert(model.latestProgress == 0.0 && model.lastPersistedProgress == 0.0 && model.manualUnreadOverride)

    // Resting or rubber-banding near bottom after tapping "已读完 -> 标记已读" must NOT overwrite 0.0 on exit
    model.update(progress: 0.99, paragraphCount: 8, onAutoDismissResume: {}, onPersist: { p, idx in persisted.append((p, idx)) })
    assert(model.latestProgress == 0.0 && model.manualUnreadOverride)
    model.flushPendingPersist(paragraphCount: 8, onPersist: { p, idx in persisted.append((p, idx)) })
    assert(persisted.isEmpty, "flushPendingPersist must not undo manual unread override: \(persisted)")

    // Scrolling back near top clears override and resumes normal reading progress tracking
    model.update(progress: 0.10, paragraphCount: 8, onAutoDismissResume: {}, onPersist: { p, idx in persisted.append((p, idx)) })
    assert(!model.manualUnreadOverride && abs(model.latestProgress - 0.10) < 0.0001)
    model.update(progress: 0.50, paragraphCount: 8, onAutoDismissResume: {}, onPersist: { p, idx in persisted.append((p, idx)) })
    model.flushPendingPersist(paragraphCount: 8, onPersist: { p, idx in persisted.append((p, idx)) })
    assert(persisted.count == 1 && abs(persisted[0].0 - 0.50) < 0.0001 && persisted[0].1 == 4)
}

// iPad wide-screen horizontal popover X-tracking & clamping checks
assert(
    ReaderPopoverGeometryProbe.computePopoverHorizontalOffset(
        anchorMidX: 340,
        anchorWidth: 48,
        containerMinX: 0,
        containerWidth: 440,
        cardWidth: 412
    ) == 0,
    "Compact iPhone portrait must stay centered at xOffset = 0"
)
let ipadRightShift = ReaderPopoverGeometryProbe.computePopoverHorizontalOffset(
    anchorMidX: 838,
    anchorWidth: 64,
    containerMinX: 0,
    containerWidth: 1112,
    cardWidth: 420,
    sideMargin: 20
)
assert(abs(ipadRightShift - 282) < 0.01, "Expected +282pt right shift on 1112pt iPad Landscape, got \(ipadRightShift)")
let ipadExtremeRightClamp = ReaderPopoverGeometryProbe.computePopoverHorizontalOffset(
    anchorMidX: 1090,
    anchorWidth: 48,
    containerMinX: 0,
    containerWidth: 1112,
    cardWidth: 420,
    sideMargin: 20
)
assert(abs(ipadExtremeRightClamp - 326) < 0.01, "Expected +326pt clamped shift, got \(ipadExtremeRightClamp)")
let ipadExtremeLeftClamp = ReaderPopoverGeometryProbe.computePopoverHorizontalOffset(
    anchorMidX: 24,
    anchorWidth: 48,
    containerMinX: 0,
    containerWidth: 1112,
    cardWidth: 420,
    sideMargin: 20
)
assert(abs(ipadExtremeLeftClamp - (-326)) < 0.01, "Expected -326pt clamped shift, got \(ipadExtremeLeftClamp)")

// Standalone heading inference & duplicate Paragraph-01 stripping checks
let ocrEssayBody = "The Craft of Deep Reading\n\nReading great essays slowly is an extraordinary habit.\n\nSecond paragraph follows."
let inferredEssay = OCRTextPostProcessor.inferTitleAndStandaloneHeading(from: ocrEssayBody)
assert(inferredEssay?.inferredTitle == "The Craft of Deep Reading")
assert(inferredEssay?.standaloneHeading == "The Craft of Deep Reading")
let strippedEssayBody = OCRTextPostProcessor.stripLeadingInferredHeading(
    from: ocrEssayBody,
    finalTitle: "The Craft of Deep Reading",
    inferredHeading: inferredEssay?.standaloneHeading
)
assert(
    strippedEssayBody == "Reading great essays slowly is an extraordinary habit.\n\nSecond paragraph follows.",
    "Expected standalone heading stripped from Paragraph 01, got:\n\(strippedEssayBody)"
)
// If user customizes title, original body must stay untouched
assert(
    OCRTextPostProcessor.stripLeadingInferredHeading(
        from: ocrEssayBody,
        finalTitle: "My Custom Notes",
        inferredHeading: inferredEssay?.standaloneHeading
    ) == ocrEssayBody
)
// Sentence ending with period is NOT a standalone heading and must NOT be stripped
let sentenceStartBody = "Small daily habits compound.\n\nKeep reading every evening."
let inferredSent = OCRTextPostProcessor.inferTitleAndStandaloneHeading(from: sentenceStartBody)
assert(inferredSent?.inferredTitle == "Small daily habits compound." && inferredSent?.standaloneHeading == nil)
assert(
    OCRTextPostProcessor.stripLeadingInferredHeading(
        from: sentenceStartBody,
        finalTitle: "Small daily habits compound.",
        inferredHeading: inferredSent?.standaloneHeading
    ) == sentenceStartBody
)

// SpeechService stale-utterance ObjectIdentifier + epoch guard checks (rapid double speed-cycle / skip / loop sleep)
final class DummyUtterance {}
var speechGuard = SpeechUtteranceCallbackGuard()
let u1 = DummyUtterance()
let u2 = DummyUtterance()
let u3 = DummyUtterance()

let (id1, epoch1) = speechGuard.beginNewUtterance(u1)
assert(speechGuard.matchesActive(id1) && speechGuard.matchesAfterDelay(targetID: id1, capturedEpoch: epoch1))

// Rapid 1st speed tap replaces u1 -> u2; rapid 2nd speed tap replaces u2 -> u3
speechGuard.clearActiveUtterance()
let (id2, _) = speechGuard.beginNewUtterance(u2)
speechGuard.clearActiveUtterance()
let (id3, epoch3) = speechGuard.beginNewUtterance(u3)

// Late async didFinish callbacks for stopped u1 and u2 must be deterministically rejected!
assert(!speechGuard.matchesActive(id1), "Stale utterance u1 didFinish must be rejected")
assert(!speechGuard.matchesActive(id2), "Stale utterance u2 didFinish must be rejected")
assert(!speechGuard.matchesAfterDelay(targetID: id1, capturedEpoch: epoch1), "Delayed loop replay for u1 must be rejected")

// Only active utterance u3 matches until stopped
assert(speechGuard.matchesActive(id3) && speechGuard.matchesAfterDelay(targetID: id3, capturedEpoch: epoch3))
speechGuard.clearActiveUtterance()
assert(!speechGuard.matchesActive(id3) && speechGuard.activeUtteranceID == nil)

// Round 1 regressions:
// (a) Accented Latin tokenization ("café", "résumé", "naïve", "cliché")
let accentedTokens = LocalDictionaryEngine.tokenizeWords("A naïve résumé at the café avoids cliché.")
assert(accentedTokens.map(\.text) == ["A", "naïve", "résumé", "at", "the", "café", "avoids", "cliché"],
       "Accented loanwords must stay intact, got \(accentedTokens.map(\.text))")

// (b) LookupSelection.activateScope(.phrase) & expandRight() must expand matchedPhrase forward, never shrink backwards
let phraseSent = ArticleSentence(id: "s_ph", index: 0, text: "It all boils down to one simple rule.")
let phraseToks = LocalDictionaryEngine.tokenizeWords(phraseSent.text)
let phrasePara = ArticleParagraph(id: "p_ph", index: 0, sentences: [phraseSent])
let nsSent = phraseSent.text as NSString
let matchedSpan = DetectedPhraseSpan(text: "boils down to", nsRange: nsSent.range(of: "boils down to"), zh: "归结为", note: "", isFromAI: false)
var lookupSel = LookupSelection(
    paragraphIndex: 0,
    sentenceIndex: 0,
    paragraph: phrasePara,
    sentence: phraseSent,
    activeScope: .word,
    wordTokens: phraseToks,
    selectedStartTokenIndex: 2, // "boils"
    selectedEndTokenIndex: 2,
    matchedPhrase: matchedSpan
)
lookupSel.activateScope(.phrase)
assert(lookupSel.selectedStartTokenIndex == 2 && lookupSel.selectedEndTokenIndex == 4 && lookupSel.activeText == "boils down to")
lookupSel.expandRight()
assert(lookupSel.selectedStartTokenIndex == 2 && lookupSel.selectedEndTokenIndex == 5 && lookupSel.activeText == "boils down to one",
       "expandRight() after phrase activation must expand to 'boils down to one', got '\(lookupSel.activeText)'")

// (c) OCR preserves Roman-letter English words ("civil", "vivid", "mild"), dynamic compounds ("evidence-based"), repairs "state-ment", and keeps "Dr. Smith"
let round1Known: Set<String> = ["civil", "vivid", "mild", "discourse", "evidence", "based", "statement", "doctor", "smith", "arrived"]
let ocrEdgePage = """
iv
Keep civil
vivid
mild discourse grounded in evidence-
based state-
ment analysis when Dr.
Smith arrived.
xii
"""
let ocrEdgeCleaned = OCRTextPostProcessor.cleanPlainTextPages([ocrEdgePage], isKnownWord: { round1Known.contains($0) })
assert(ocrEdgeCleaned.contains("Keep civil vivid mild discourse"), "Interior English words made of Roman numeral letters must NOT be deleted:\n\(ocrEdgeCleaned)")
assert(ocrEdgeCleaned.contains("evidence-based"), "Dynamic compound hyphen must be preserved:\n\(ocrEdgeCleaned)")
assert(ocrEdgeCleaned.contains("statement"), "Broken word state-\\nment must repair to statement:\n\(ocrEdgeCleaned)")
assert(ocrEdgeCleaned.contains("Dr. Smith arrived."), "Abbreviation Dr. at line end must not split paragraph:\n\(ocrEdgeCleaned)")

// (d) MarkdownParser streaming incremental prefix cache parity
let mdStep1 = "# 语境精讲\n1. **核心含义**：归结为\n2. 地道例句"
let mdStep2 = mdStep1 + "与延伸搭配\n- `boil down to` 常见于口语总结"
let blocks1 = MarkdownParser.parseBlocks(mdStep1)
let blocks2 = MarkdownParser.parseBlocks(mdStep2)
assert(blocks1.count == 3 && blocks2.count == 4 && blocks2[0] == blocks1[0] && blocks2[1] == blocks1[1])

// (e) Round 2 curly-apostrophe & non-word boundary wholeTermRegexPattern check
let dontPat = LookupDedupProbe.wholeTermRegexPattern(for: "don't")!
let dontRe = try NSRegularExpression(pattern: dontPat, options: [.caseInsensitive])
let curlySent = "People don’t quit because of willpower; 'cause habits matter."
assert(dontRe.firstMatch(in: curlySent, range: NSRange(location: 0, length: (curlySent as NSString).length)) != nil,
       "wholeTermRegexPattern('don\\'t') must match curly-apostrophe 'don’t'!")
let causePat = LookupDedupProbe.wholeTermRegexPattern(for: "'cause")!
let causeRe = try NSRegularExpression(pattern: causePat, options: [.caseInsensitive])
assert(causeRe.firstMatch(in: curlySent, range: NSRange(location: 0, length: (curlySent as NSString).length)) != nil,
       "wholeTermRegexPattern('\\'cause') must match leading-apostrophe word!")

print("[PASS] Swift 6 OCR, stub inflection, POS formatting, compound lookup, unread reset, iPad popover X, heading dedup & speech utterance guard tests passed")
'''
    combined = "\n".join([ocr_swift, inflection_helpers, test_swift])
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=combined, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"OCR/Inflection Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def check_audio_alignment_chunker_cache_and_player_swift6() -> None:
    fsrs_swift = (SWIFT_DIR / "Core" / "FSRSEngine.swift").read_text(encoding="utf-8")
    origin_guard_swift = (SWIFT_DIR / "Core" / "ServerOriginGuard.swift").read_text(encoding="utf-8")
    models_raw = (SWIFT_DIR / "Core" / "Models.swift").read_text(encoding="utf-8")
    models_core = models_raw.split("public enum LookupScope:")[0].replace("import CoreGraphics", "")
    aligner_swift = (SWIFT_DIR / "Core" / "TranscriptAligner.swift").read_text(encoding="utf-8")
    cache_raw = (SWIFT_DIR / "Core" / "AudioDiskCache.swift").read_text(encoding="utf-8")
    player_raw = (SWIFT_DIR / "Core" / "AudioTrackPlayer.swift").read_text(encoding="utf-8")
    providers_raw = (SWIFT_DIR / "Services" / "ProviderModels.swift").read_text(encoding="utf-8")
    api_raw = (SWIFT_DIR / "Services" / "AnyReadAPIClient.swift").read_text(encoding="utf-8")

    m_player_origin = re.search(
        r"(private nonisolated static func normalizedOrigin.*?public nonisolated static func resolveRemoteAudioURL.*?\n    \})",
        player_raw,
        re.DOTALL,
    )
    assert m_player_origin, "Could not locate shouldAttachServerBearer / resolveRemoteAudioURL in AudioTrackPlayer.swift"

    m_api_seg = re.search(
        r"(private static let safeSegmentChars.*?public nonisolated static func encodePathSegment.*?\n    \})",
        api_raw,
        re.DOTALL,
    )
    assert m_api_seg, "Could not locate encodePathSegment in AnyReadAPIClient.swift"

    m_cache_entries = re.search(
        r"(public struct AudioCacheEntryInfo:.*?public struct AudioCacheStats:.*?\n\})",
        cache_raw,
        re.DOTALL,
    )
    assert m_cache_entries, "Could not locate AudioCacheEntryInfo / AudioCacheStats in AudioDiskCache.swift"

    m_cache_statics = re.search(
        r"(public static func safeCacheKey.*?public static func looksLikeValidAudioHeader.*?\n    \})",
        cache_raw,
        re.DOTALL,
    )
    assert m_cache_statics, "Could not locate pure static methods in AudioDiskCache.swift"

    m_timeline = re.search(
        r"(public struct TimedSentenceItem:.*?public enum AudioSentenceTimelineEngine \{.*?\n\})",
        player_raw,
        re.DOTALL,
    )
    assert m_timeline, "Could not locate TimedSentenceItem / AudioSentenceTimelineEngine in AudioTrackPlayer.swift"

    m_speech_cfg = re.search(
        r"(public enum SpeechAlignmentPriority:.*)",
        providers_raw,
        re.DOTALL,
    )
    assert m_speech_cfg, "Could not locate SpeechAlignmentPriority / SpeechAudioConfig in ProviderModels.swift"

    stubs_and_probes = (
        "public enum AppTheme {\n"
        "    public static func platformLabel(_ p: String) -> String { p }\n"
        "    public static func displayAuthor(_ a: String) -> String? { a.isEmpty ? nil : a }\n"
        "}\n"
        "public enum KeychainStore {\n"
        "    public static func hasValue(account: String) -> Bool { account == \"speech_key_groq\" }\n"
        "}\n"
        f"{m_cache_entries.group(1)}\n"
        f"public enum AudioDiskCacheProbe {{\n    public static let defaultMaxBytes: Int64 = 500 * 1024 * 1024\n{m_cache_statics.group(1)}\n}}\n"
        f"public enum AudioTrackOriginProbe {{\n{m_player_origin.group(1)}\n}}\n"
        f"public enum AnyReadAPIError: Error {{ case invalidURL(String) }}\n"
        f"public enum APISegmentProbe {{\n{m_api_seg.group(1)}\n}}\n"
        f"{m_timeline.group(1)}\n"
        f"{m_speech_cfg.group(1)}\n"
    )

    test_swift = r'''
// 1. Canonicalization of contractions, hyphenated compounds, and percentages
assert(TranscriptAligner.canonicalizeToken("Don’t") == ["do", "not"])
assert(TranscriptAligner.canonicalizeToken("won't") == ["will", "not"])
assert(TranscriptAligner.canonicalizeToken("I'm") == ["i", "am"])
assert(TranscriptAligner.canonicalizeToken("high-agency,") == ["high", "agency"])
assert(TranscriptAligner.canonicalizeToken("5%") == ["5", "percent"])
assert(TranscriptAligner.canonicalizeToken("five") == ["5"])

// 2. Groq verbose_json (words + segment-only fallback) & Deepgram nova-3 JSON parsers
let groqWordsJSON = """
{
  "duration": 9.42,
  "words": [
    {"word": "Do", "start": 0.18, "end": 0.34},
    {"word": "not", "start": 0.34, "end": 0.56},
    {"word": "wait", "start": 0.56, "end": 0.92},
    {"word": "for", "start": 0.92, "end": 1.10},
    {"word": "high", "start": 1.10, "end": 1.38},
    {"word": "agency", "start": 1.38, "end": 1.90},
    {"word": "moments.", "start": 1.90, "end": 2.48}
  ]
}
""".data(using: .utf8)!
let parsedGroq = try ASRResponseParser.parseGroqVerboseJSON(groqWordsJSON)
assert(parsedGroq.words.count == 7 && abs((parsedGroq.durationSec ?? 0) - 9.42) < 0.01)
assert(parsedGroq.words[0].startMs == 180 && parsedGroq.words[6].endMs == 2480)

let groqSegFallbackJSON = """
{
  "duration": 3.0,
  "segments": [
    {"text": "Small habits compound fast.", "start": 0.20, "end": 2.60}
  ]
}
""".data(using: .utf8)!
let parsedGroqSeg = try ASRResponseParser.parseGroqVerboseJSON(groqSegFallbackJSON)
assert(parsedGroqSeg.words.count == 4 && parsedGroqSeg.words.first?.startMs == 200 && parsedGroqSeg.words.last?.endMs == 2600)

let deepgramJSON = """
{
  "metadata": {"duration": 6.80},
  "results": {
    "channels": [{
      "alternatives": [{
        "words": [
          {"word": "five", "punctuated_word": "Five", "start": 0.30, "end": 0.62},
          {"word": "percent", "punctuated_word": "percent", "start": 0.62, "end": 1.12},
          {"word": "compounds", "punctuated_word": "compounds.", "start": 1.12, "end": 1.88}
        ]
      }]
    }]
  }
}
""".data(using: .utf8)!
let parsedDG = try ASRResponseParser.parseDeepgramListenJSON(deepgramJSON)
assert(parsedDG.words.count == 3 && parsedDG.words[0].word == "Five" && abs((parsedDG.durationSec ?? 0) - 6.80) < 0.01)

// 3. Deterministic Monotonic Aligner: contractions, spoken fillers, Agent edits, omitted sentence interpolation
let alignParagraphs = [
    ArticleParagraph(
        id: "p0",
        index: 0,
        zh: "不要等待所谓高能时刻，微小的改进每天复利。",
        sentences: [
            ArticleSentence(
                id: "p0_s0",
                index: 0,
                text: "Don't wait for high-agency moments to begin.",
                zh: "不要等到高主动性时刻才开始。",
                phrases: [ArticlePhrase(text: "high-agency", startChar: 15, endChar: 26, zh: "高主动性的")]
            ),
            ArticleSentence(
                id: "p0_s1",
                index: 1,
                text: "This brief editorial bridge has no spoken tokens.",
                zh: "这句导读补充在原声中未直接念出。"
            ),
            ArticleSentence(
                id: "p0_s2",
                index: 2,
                text: "Even a 5% daily gain compounds into extraordinary mastery.",
                zh: "哪怕每天百分之五的进步也会复利成非凡的精通。"
            ),
        ]
    ),
    ArticleParagraph(
        id: "p1",
        index: 1,
        zh: "保持冷静的节奏。",
        sentences: [
            ArticleSentence(
                id: "p1_s0",
                index: 0,
                text: "Keep a calm rhythm every evening.",
                zh: "每天傍晚保持平静的节奏。"
            )
        ]
    ),
]

let noisyASRWords: [ASRTimedWord] = [
    ASRTimedWord(word: "uh", startSec: 0.05, endSec: 0.18),
    ASRTimedWord(word: "Do", startSec: 0.25, endSec: 0.42),
    ASRTimedWord(word: "not", startSec: 0.42, endSec: 0.65),
    ASRTimedWord(word: "wait", startSec: 0.65, endSec: 0.98),
    ASRTimedWord(word: "for", startSec: 0.98, endSec: 1.15),
    ASRTimedWord(word: "high", startSec: 1.15, endSec: 1.45),
    ASRTimedWord(word: "agency", startSec: 1.45, endSec: 1.95),
    ASRTimedWord(word: "moments", startSec: 1.95, endSec: 2.40),
    ASRTimedWord(word: "to", startSec: 2.40, endSec: 2.55),
    ASRTimedWord(word: "begin.", startSec: 2.55, endSec: 3.10),
    // Gap 3.10s .. 5.20s where p0_s1 can safely interpolate without overlapping!
    ASRTimedWord(word: "Even", startSec: 5.20, endSec: 5.50),
    ASRTimedWord(word: "a", startSec: 5.50, endSec: 5.62),
    ASRTimedWord(word: "five", startSec: 5.62, endSec: 5.95),
    ASRTimedWord(word: "percent", startSec: 5.95, endSec: 6.42),
    ASRTimedWord(word: "daily", startSec: 6.42, endSec: 6.80),
    ASRTimedWord(word: "improvement", startSec: 6.80, endSec: 7.35), // Agent edited "improvement" -> "gain"
    ASRTimedWord(word: "compounds", startSec: 7.35, endSec: 7.95),
    ASRTimedWord(word: "into", startSec: 7.95, endSec: 8.20),
    ASRTimedWord(word: "extraordinary", startSec: 8.20, endSec: 9.05),
    ASRTimedWord(word: "mastery.", startSec: 9.05, endSec: 9.80),
    ASRTimedWord(word: "Keep", startSec: 10.40, endSec: 10.72),
    ASRTimedWord(word: "a", startSec: 10.72, endSec: 10.85),
    ASRTimedWord(word: "calm", startSec: 10.85, endSec: 11.25),
    ASRTimedWord(word: "rhythm", startSec: 11.25, endSec: 11.70),
    ASRTimedWord(word: "every", startSec: 11.70, endSec: 12.05),
    ASRTimedWord(word: "evening.", startSec: 12.05, endSec: 12.75),
]

let aligned = TranscriptAligner.align(paragraphs: alignParagraphs, asrWords: noisyASRWords, audioDurationSec: 13.0)
assert(aligned.timestamps.count == 4, "Expected 4 aligned sentences, got \(aligned.timestamps.count)")
assert(aligned.matchedWords >= 20, "Expected high word match despite contractions/edits, got \(aligned.matchedWords)")
let maxDurMs = 13_000
for i in 0..<aligned.timestamps.count {
    let t = aligned.timestamps[i]
    assert(t.startMs >= 0 && t.startMs < t.endMs && t.endMs <= maxDurMs, "Invalid bounds at \(i): \(t)")
    if i > 0 {
        assert(aligned.timestamps[i - 1].endMs <= t.startMs, "Non-monotonic overlap between \(i-1) and \(i): \(aligned.timestamps)")
    }
}
// Verify anchor accuracy & lossless metadata preservation
assert(abs(aligned.timestamps[0].startMs - 190) <= 80, "Expected p0_s0 near 190ms (250ms - 60ms pad), got \(aligned.timestamps[0].startMs)")
assert(abs(aligned.timestamps[0].endMs - 3170) <= 100, "Expected p0_s0 end near 3170ms, got \(aligned.timestamps[0].endMs)")
assert(aligned.timestamps[1].startMs >= aligned.timestamps[0].endMs && aligned.timestamps[1].endMs <= aligned.timestamps[2].startMs)
assert(abs(aligned.timestamps[2].startMs - 5140) <= 100, "Expected p0_s2 near 5140ms, got \(aligned.timestamps[2].startMs)")
assert(abs(aligned.timestamps[3].startMs - 10340) <= 100, "Expected p1_s0 near 10340ms, got \(aligned.timestamps[3].startMs)")
assert(aligned.paragraphs[0].sentences[0].phrases.count == 1 && aligned.paragraphs[0].sentences[0].zh == "不要等到高主动性时刻才开始。")

// Empty ASR fallback must still produce strictly monotonic bounds
let emptyFallback = TranscriptAligner.align(paragraphs: alignParagraphs, asrWords: [], audioDurationSec: 12.0)
assert(emptyFallback.timestamps.count == 4 && emptyFallback.matchedWords == 0)
for i in 0..<emptyFallback.timestamps.count {
    assert(emptyFallback.timestamps[i].startMs < emptyFallback.timestamps[i].endMs)
    if i > 0 { assert(emptyFallback.timestamps[i - 1].endMs <= emptyFallback.timestamps[i].startMs) }
}

// 4. TTSChunkPlanner: natural paragraph packing <= 1,800 chars + extreme > 2,600-char single-sentence clause splitting
var longParas: [ArticleParagraph] = []
for p in 0..<8 {
    let sents = (0..<5).map { s in
        ArticleSentence(
            id: "lp\(p)_s\(s)",
            index: s,
            text: "Paragraph \(p) sentence \(s) explores sustainable deliberate practice, clear mental models, and calm daily reading habits across mediums."
        )
    }
    longParas.append(ArticleParagraph(id: "lp\(p)", index: p, sentences: sents))
}
let monsterSentence = Array(repeating: "When an unedited podcast transcript runs on without a period, good clause boundaries still keep prosody natural;", count: 26).joined(separator: " ")
assert(monsterSentence.count > 2600, "Expected monster sentence > 2600 chars")
longParas.append(ArticleParagraph(
    id: "lp_monster",
    index: 8,
    sentences: [ArticleSentence(id: "s_monster", index: 0, text: monsterSentence)]
))

let chunks = TTSChunkPlanner.planChunks(paragraphs: longParas, maxChars: 1800)
assert(chunks.count >= 5, "Expected multiple chunks for > 8000 chars, got \(chunks.count)")
for ch in chunks {
    assert(!ch.text.isEmpty && ch.charCount <= 1800 && ch.charCount < TTSChunkPlanner.deepgramHardLimit,
           "Chunk \(ch.index) violated 1800-char safety cap: \(ch.charCount)")
}
let allChunkSentenceIds = chunks.flatMap(\.sentenceIds)
assert(allChunkSentenceIds.count == 41 && allChunkSentenceIds.last == "s_monster",
       "Every sentence ID must be accounted for exactly once: \(allChunkSentenceIds.count)")

// Synthesized-chunk fallback alignment (when Groq is unconfigured)
var simCursor = 0
let chunkTimings: [(startMs: Int, endMs: Int)] = chunks.map { ch in
    let dur = max(1200, ch.charCount * 55)
    let item = (startMs: simCursor, endMs: simCursor + dur)
    simCursor += dur + 350
    return item
}
let synthAligned = TranscriptAligner.alignFromSynthesizedChunks(
    paragraphs: longParas,
    chunks: chunks,
    chunkTimingsMs: chunkTimings,
    totalDurationMs: simCursor
)
assert(synthAligned.timestamps.count == 41)
for i in 0..<synthAligned.timestamps.count {
    let cur = synthAligned.timestamps[i]
    assert(cur.startMs >= 0 && cur.startMs < cur.endMs && cur.endMs <= simCursor)
    if i > 0 { assert(synthAligned.timestamps[i - 1].endMs <= cur.startMs) }
}

// 5. AudioDiskCache 500 MiB LRU + active-playing track protection + header validation
let mb: Int64 = 1024 * 1024
let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
let cacheEntries: [AudioCacheEntryInfo] = [
    // Oldest & huge, BUT currently playing -> MUST NOT be evicted!
    AudioCacheEntryInfo(key: "art_playing", fileName: "art_playing.m4a", byteSize: 220 * mb, lastAccessedAt: baseDate),
    AudioCacheEntryInfo(key: "art_old_1", fileName: "art_old_1.m4a", byteSize: 150 * mb, lastAccessedAt: baseDate.addingTimeInterval(60)),
    AudioCacheEntryInfo(key: "art_old_2", fileName: "art_old_2.mp3", byteSize: 140 * mb, lastAccessedAt: baseDate.addingTimeInterval(120)),
    AudioCacheEntryInfo(key: "art_recent", fileName: "art_recent.m4a", byteSize: 130 * mb, lastAccessedAt: baseDate.addingTimeInterval(600)),
]
// Total = 640 MiB > 500 MiB; evicting art_old_1 (150 MiB) brings remaining to 490 MiB <= 500 MiB while sparing art_playing!
let evicted = AudioDiskCacheProbe.selectFilesForEviction(
    entries: cacheEntries,
    maxBytes: AudioDiskCacheProbe.defaultMaxBytes,
    protectedKeys: ["art_playing"]
)
assert(evicted == ["art_old_1.m4a"], "Expected only oldest unprotected file evicted, got \(evicted)")
assert(!evicted.contains("art_playing.m4a"), "Protected active track must never be evicted!")

let m4aHeader = Data([0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20, 0x00, 0x00])
let mp3ID3Header = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F, 0x00, 0x00])
let mp3SyncHeader = Data([0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
let htmlGarbage = Data("<!DOCTYPE html><html>Error</html>".utf8)
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(m4aHeader) == (true, "m4a"))
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(mp3ID3Header) == (true, "mp3"))
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(mp3SyncHeader) == (true, "mp3"))
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(htmlGarbage).valid == false)
assert(AudioDiskCacheProbe.safeCacheKey(for: "art_valid-01") == "art_valid-01")
assert(AudioDiskCacheProbe.safeCacheKey(for: "../etc/passwd").hasPrefix("art_"))

// 6. AudioSentenceTimelineEngine: O(log N) lookup, single-sentence loop boundary, and speed presets
let timeline = AudioSentenceTimelineEngine.buildTimeline(from: aligned.paragraphs, fallbackDurationSec: 13)
assert(timeline.count == 4)
assert(AudioSentenceTimelineEngine.activeIndex(at: 0, in: timeline, hintIndex: 0) == 0)
assert(AudioSentenceTimelineEngine.activeIndex(at: 1500, in: timeline, hintIndex: 0) == 0)
assert(AudioSentenceTimelineEngine.activeIndex(at: 6500, in: timeline, hintIndex: 0) == 2)
assert(AudioSentenceTimelineEngine.activeIndex(at: 11500, in: timeline, hintIndex: 3) == 3)
assert(AudioSentenceTimelineEngine.shouldTriggerSentenceLoop(currentTimeMs: timeline[0].endMs - 10, activeItem: timeline[0], isLooping: true) == false)
assert(AudioSentenceTimelineEngine.shouldTriggerSentenceLoop(currentTimeMs: timeline[0].endMs, activeItem: timeline[0], isLooping: true) == true)
assert(AudioSentenceTimelineEngine.shouldTriggerSentenceLoop(currentTimeMs: timeline[0].endMs + 200, activeItem: timeline[0], isLooping: false) == false)

var curSpeed: Float = 1.0
curSpeed = AudioSentenceTimelineEngine.nextSpeed(after: curSpeed)
assert(abs(curSpeed - 1.15) < 0.001 && AudioSentenceTimelineEngine.speedLabel(for: curSpeed) == "1.15×")
curSpeed = AudioSentenceTimelineEngine.nextSpeed(after: curSpeed)
assert(abs(curSpeed - 1.30) < 0.001 && AudioSentenceTimelineEngine.speedLabel(for: curSpeed) == "1.3×")
curSpeed = AudioSentenceTimelineEngine.nextSpeed(after: curSpeed)
assert(abs(curSpeed - 0.75) < 0.001 && AudioSentenceTimelineEngine.speedLabel(for: curSpeed) == "0.75×")

// 7. SpeechAudioConfig defaults, curated Aura-2 voices & sanitization
assert(DeepgramVoicePreset.defaultVoiceId == "aura-2-thalia-en")
assert(DeepgramVoicePreset.curated.count >= 8 && DeepgramVoicePreset.curated.allSatisfy { $0.id.hasPrefix("aura-2-") && $0.id.hasSuffix("-en") })
assert(SpeechAudioConfig.sanitizedVoiceId("  Aura-2-Luna-EN ") == "aura-2-luna-en")
assert(SpeechAudioConfig.sanitizedVoiceId("https://evil.example/inject") == "aura-2-thalia-en")
let emptySpeechCfg = try JSONDecoder().decode(SpeechAudioConfig.self, from: Data("{}".utf8))
assert(emptySpeechCfg.groqModel == "whisper-large-v3-turbo" && emptySpeechCfg.deepgramASRModel == "nova-3")
assert(emptySpeechCfg.deepgramVoiceId == "aura-2-thalia-en" && emptySpeechCfg.alignmentPriority == .groqFirst)
assert(emptySpeechCfg.statusSummaryLabel == "Groq")

// 8. Same-origin Bearer credential guard & strict API path segment encoding
let hostedAudioURL = URL(string: "https://read.example.com/v1/articles/art_01/audio")!
let externalPodcastURL = URL(string: "https://cdn.podcast.example/ep42.mp3")!
let downgradedHTTPURL = URL(string: "http://read.example.com/v1/articles/art_01/audio")!
let differentPortURL = URL(string: "https://read.example.com:8443/v1/articles/art_01/audio")!
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: hostedAudioURL, serverBaseURL: "https://read.example.com/v1") == true)
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: hostedAudioURL, serverBaseURL: "https://read.example.com:443/read/v1") == true)
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: externalPodcastURL, serverBaseURL: "https://read.example.com/v1") == false, "Must NEVER send owner Bearer token to external podcast CDN!")
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: downgradedHTTPURL, serverBaseURL: "https://read.example.com/v1") == false, "Must NEVER send HTTPS Bearer token over downgraded HTTP!")
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: differentPortURL, serverBaseURL: "https://read.example.com/v1") == false)
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: hostedAudioURL, serverBaseURL: "") == false)
let publicPlainAudioURL = URL(string: "http://read.example.com/v1/articles/art_01/audio")!
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: publicPlainAudioURL, serverBaseURL: "http://read.example.com/v1") == false, "Must NEVER send Bearer token over public plaintext HTTP!")
let lanPlainAudioURL = URL(string: "http://192.168.1.20:9620/v1/articles/art_01/audio")!
assert(AudioTrackOriginProbe.shouldAttachServerBearer(remoteURL: lanPlainAudioURL, serverBaseURL: "http://192.168.1.20:9620/v1") == true)

assert((try? APISegmentProbe.encodePathSegment("550e8400-e29b-41d4-a716-446655440000")) == "550e8400-e29b-41d4-a716-446655440000")
assert((try? APISegmentProbe.encodePathSegment("..")) == nil, "Must reject dot-dot path traversal")
assert((try? APISegmentProbe.encodePathSegment("art/../admin")) == nil, "Must reject slash in path segment")
assert((try? APISegmentProbe.encodePathSegment("   ")) == nil)

// 9. IPv6 [::1] & subpath (/read/v1, /subpath/v1) remote audio URL resolution + exact audioBearer matching
let sampleAudioArticle = ReadArticle(
    id: "art_ipv6_01",
    title: "IPv6 & Subpath Audio Probe",
    sourcePlatform: "web",
    sourceAuthor: "Tester",
    publishedAt: "2026-12-08",
    submittedBy: "tester",
    audioUrl: "/v1/articles/art_ipv6_01/audio",
    audioSource: "original",
    paragraphs: [],
    wordCount: 0,
    sentenceCount: 0
)
let resolvedIPv6 = AudioTrackOriginProbe.resolveRemoteAudioURL(article: sampleAudioArticle, serverBaseURL: "http://[::1]:9620/v1")
assert(resolvedIPv6?.absoluteString == "http://[::1]:9620/v1/articles/art_ipv6_01/audio", "IPv6 literal brackets must be preserved, got \(String(describing: resolvedIPv6))")
assert(AudioTrackOriginProbe.audioBearer(for: resolvedIPv6!, articleId: "art_ipv6_01", serverBaseURL: "http://[::1]:9620/v1", token: "tok_v6") == "tok_v6")

let resolvedReadSub = AudioTrackOriginProbe.resolveRemoteAudioURL(article: sampleAudioArticle, serverBaseURL: "https://read.example.com/read/v1")
assert(resolvedReadSub?.absoluteString == "https://read.example.com/read/v1/articles/art_ipv6_01/audio")
assert(AudioTrackOriginProbe.audioBearer(for: resolvedReadSub!, articleId: "art_ipv6_01", serverBaseURL: "https://read.example.com/read/v1", token: "tok_read") == "tok_read")

let resolvedCustomSub = AudioTrackOriginProbe.resolveRemoteAudioURL(article: sampleAudioArticle, serverBaseURL: "https://gw.example.com/anyread/v1/")
assert(resolvedCustomSub?.absoluteString == "https://gw.example.com/anyread/v1/articles/art_ipv6_01/audio")
assert(AudioTrackOriginProbe.audioBearer(for: resolvedCustomSub!, articleId: "art_ipv6_01", serverBaseURL: "https://gw.example.com/anyread/v1/", token: "tok_sub") == "tok_sub")
assert(AudioTrackOriginProbe.audioBearer(for: externalPodcastURL, articleId: "art_ipv6_01", serverBaseURL: "https://gw.example.com/anyread/v1/", token: "tok_sub") == "")

// 10. Round 1 regressions: WAV + zero-padded MP3 cache headers, partial nil chunk interpolation, and O(N+M) long unanchored DP
let wavHeader = Data("RIFF\u{24}\u{08}\u{00}\u{00}WAVEfmt ".utf8)
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(wavHeader) == (true, "wav"))
var paddedMp3 = Data(repeating: 0, count: 24)
paddedMp3.append(contentsOf: [0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1F])
assert(AudioDiskCacheProbe.looksLikeValidAudioHeader(paddedMp3) == (true, "mp3"))

let partialParas = [
    ArticleParagraph(id: "pp0", index: 0, sentences: [
        ArticleSentence(id: "ps0", index: 0, text: "First spoken sentence."),
        ArticleSentence(id: "ps_empty", index: 1, text: "   "),
        ArticleSentence(id: "ps2", index: 2, text: "Third spoken sentence."),
    ])
]
let partialChunks = [
    TTSChunk(index: 0, text: "First spoken sentence.", sentenceIds: ["ps0"]),
    TTSChunk(index: 1, text: "Third spoken sentence.", sentenceIds: ["ps2"]),
]
let partialAligned = TranscriptAligner.alignFromSynthesizedChunks(
    paragraphs: partialParas,
    chunks: partialChunks,
    chunkTimingsMs: [(startMs: 0, endMs: 1800), (startMs: 2150, endMs: 4200)],
    totalDurationMs: 4200
)
assert(partialAligned.timestamps.count == 3)
assert(partialAligned.timestamps[0].endMs <= 2000 && partialAligned.timestamps[2].startMs >= 1950,
       "Single unmapped sentence must interpolate inside gap without discarding measured chunk timings: \(partialAligned.timestamps)")

// O(N+M) bounded DP on 1,200 unanchored repetitive tokens
let unanchoredSents = (0..<120).map { idx in
    ArticleSentence(id: "u_\(idx)", index: idx, text: "alpha beta gamma delta epsilon zeta eta theta iota kappa")
}
let unanchoredAsr = (0..<1200).map { idx in
    ASRTimedWord(word: "omega", startSec: Double(idx) * 0.25, endSec: Double(idx) * 0.25 + 0.22)
}
let tStart = Date()
let unanchoredRes = TranscriptAligner.align(
    paragraphs: [ArticleParagraph(id: "up0", index: 0, sentences: unanchoredSents)],
    asrWords: unanchoredAsr,
    audioDurationSec: 300.0
)
let alignElapsed = Date().timeIntervalSince(tStart)
assert(unanchoredRes.timestamps.count == 120 && alignElapsed < 1.5, "Expected fast O(N+M) bounded DP (<1.5s), took \(alignElapsed)s")

print("[PASS] Swift 6 TranscriptAligner, TTSChunkPlanner, ASR parsers, AudioDiskCache LRU, SameOrigin guard & AudioSentenceTimelineEngine tests passed")
'''
    combined = "\n".join([fsrs_swift, origin_guard_swift, models_core, aligner_swift, stubs_and_probes, test_swift])
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=combined, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"Audio/Alignment Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def check_server_origin_guard_and_sync_isolation_swift6() -> None:
    fsrs_swift = (SWIFT_DIR / "Core" / "FSRSEngine.swift").read_text(encoding="utf-8")
    origin_guard_swift = (SWIFT_DIR / "Core" / "ServerOriginGuard.swift").read_text(encoding="utf-8")
    disk_store_swift = (SWIFT_DIR / "Core" / "OriginLibraryDiskStore.swift").read_text(encoding="utf-8")
    models_raw = (SWIFT_DIR / "Core" / "Models.swift").read_text(encoding="utf-8")
    models_core = models_raw.split("public enum LookupScope:")[0].replace("import CoreGraphics", "")
    providers_raw = (SWIFT_DIR / "Services" / "ProviderModels.swift").read_text(encoding="utf-8")
    cache_raw = (SWIFT_DIR / "Core" / "AudioDiskCache.swift").read_text(encoding="utf-8")
    api_raw = (SWIFT_DIR / "Services" / "AnyReadAPIClient.swift").read_text(encoding="utf-8")

    m_status = re.search(
        r"(public struct ServerAuthStatus: Decodable, Sendable \{.*?\n\})",
        api_raw,
        re.DOTALL,
    )
    assert m_status, "Could not locate ServerAuthStatus in AnyReadAPIClient.swift"

    m_api_err = re.search(
        r"(public enum AnyReadAPIError: LocalizedError.*?)(?=\n(?:public|private) final class SameOriginAPIRedirectDelegate)",
        api_raw,
        re.DOTALL,
    )
    assert m_api_err, "Could not locate AnyReadAPIError in AnyReadAPIClient.swift"
    api_err_clean = m_api_err.group(1).replace(", StructuredDiagnosticError", "")

    store_raw = (SWIFT_DIR / "Services" / "ReadLibraryStore.swift").read_text(encoding="utf-8")
    m_merge_ann = re.search(
        r"(public nonisolated static func mergeAnnotationsPreservingLocal\(.*?\n    \})",
        store_raw,
        re.DOTALL,
    )
    assert m_merge_ann, "Could not locate mergeAnnotationsPreservingLocal in ReadLibraryStore.swift"

    m_registry = re.search(
        r"(private final class TokenOriginRegistry: @unchecked Sendable \{.*?\n\})",
        api_raw,
        re.DOTALL,
    )
    assert m_registry, "Could not locate TokenOriginRegistry in AnyReadAPIClient.swift"

    m_validate_target = re.search(
        r"(public nonisolated static func validateRequestTarget\(.*?\n    \})",
        api_raw,
        re.DOTALL,
    )
    assert m_validate_target, "Could not locate validateRequestTarget in AnyReadAPIClient.swift"

    m_speech_cfg = re.search(
        r"(public enum SpeechAlignmentPriority:.*)",
        providers_raw,
        re.DOTALL,
    )
    assert m_speech_cfg, "Could not locate SpeechAudioConfig in ProviderModels.swift"

    m_cache_entries = re.search(
        r"(public struct AudioCacheEntryInfo:.*?public struct AudioCacheStats:.*?\n\})",
        cache_raw,
        re.DOTALL,
    )
    assert m_cache_entries, "Could not locate AudioCacheEntryInfo in AudioDiskCache.swift"

    m_cache_statics = re.search(
        r"(public static func safeCacheKey.*?public static func looksLikeValidAudioHeader.*?\n    \})",
        cache_raw,
        re.DOTALL,
    )
    assert m_cache_statics, "Could not locate static cache helpers in AudioDiskCache.swift"

    support_stubs = (
        "public enum AppTheme {\n"
        "    public static func platformLabel(_ p: String) -> String { p }\n"
        "    public static func displayAuthor(_ a: String) -> String? { a.isEmpty ? nil : a }\n"
        "}\n"
        "public enum KeychainStore {\n"
        "    public static func hasValue(account: String) -> Bool { true }\n"
        "}\n"
        f"{api_err_clean}\n"
        f"{m_registry.group(1).replace('private final class TokenOriginRegistry', 'final class TokenOriginRegistry')}\n"
        f"public enum APIClientFailClosedProbe {{\n{m_validate_target.group(1).replace('nonisolated ', '')}\n}}\n"
        f"{m_cache_entries.group(1)}\n"
        f"public enum ScopedAudioCacheProbe {{\n{m_cache_statics.group(1)}\n}}\n"
        f"public enum AnnotationMergeProbe {{\n{m_merge_ann.group(1).replace('nonisolated ', '')}\n}}\n"
        f"{m_speech_cfg.group(1)}\n"
    )

    test_swift = r'''
// 1. Canonical origin normalization & strict scheme/host/port equivalence
assert(ServerOriginGuard.canonicalOrigin(for: "https://Read.Example.com/read/v1/") == "https://read.example.com:443")
assert(ServerOriginGuard.canonicalOrigin(for: "https://read.example.com:443/v1") == "https://read.example.com:443")
assert(ServerOriginGuard.canonicalOrigin(for: "https://read.example.com:8443/v1") == "https://read.example.com:8443")
assert(ServerOriginGuard.canonicalOrigin(for: "http://127.0.0.1:9620/v1") == "http://127.0.0.1:9620")
assert(ServerOriginGuard.canonicalOrigin(for: "http://[::1]:9620/v1") == "http://[::1]:9620")
assert(ServerOriginGuard.canonicalOrigin(for: "https://user:pass@read.example.com/v1") == nil, "Must reject embedded userinfo")
assert(ServerOriginGuard.canonicalOrigin(for: "https://read.example.com/v1#frag") == nil, "Must reject URL fragments")
assert(ServerOriginGuard.canonicalOrigin(for: "javascript://alert(1)") == nil)

// 2. Plaintext HTTP transport security: allow loopback/private LAN, strictly block public HTTP
assert(ServerOriginGuard.isTransportAllowed(for: "https://read.example.com/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://read.example.com/v1") == false, "Must block public domain over plaintext HTTP")
assert(ServerOriginGuard.isTransportAllowed(for: "http://8.8.8.8:9620/v1") == false, "Must block public IP over plaintext HTTP")
assert(ServerOriginGuard.isTransportAllowed(for: "http://127.0.0.1:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://localhost:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://[::1]:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://192.168.1.25:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://10.0.0.8:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://172.20.0.3:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://100.88.12.4:9620/v1") == true)
assert(ServerOriginGuard.isTransportAllowed(for: "http://macmini.local:9620/v1") == true)

// 3. Per-origin Keychain account isolation across host, scheme, and port switches
let originA = ServerOriginGuard.canonicalOrigin(for: "https://a.example.com/v1")!
let originB = ServerOriginGuard.canonicalOrigin(for: "https://b.example.com/v1")!
let originAPort = ServerOriginGuard.canonicalOrigin(for: "https://a.example.com:8443/v1")!
let kcA = ServerOriginGuard.keychainAccount(forOrigin: originA)
let kcB = ServerOriginGuard.keychainAccount(forOrigin: originB)
let kcAPort = ServerOriginGuard.keychainAccount(forOrigin: originAPort)
assert(kcA != kcB && kcA != kcAPort && kcB != kcAPort, "Distinct origins must map to distinct Keychain accounts")
assert(kcA == ServerOriginGuard.keychainAccount(forOrigin: "https://A.EXAMPLE.COM:443"))

// 4. Async race guard: BoundServerSession rejects stale epoch OR switched origin after await
let sessA = BoundServerSession(epoch: 3, origin: originA, baseURL: "https://a.example.com/v1", token: "tok_a")
assert(sessA.matches(currentEpoch: 3, currentOrigin: originA) == true)
assert(sessA.matches(currentEpoch: 4, currentOrigin: originA) == false, "Incremented epoch after re-login/logout must invalidate in-flight await")
assert(sessA.matches(currentEpoch: 3, currentOrigin: originB) == false, "Switched server origin must invalidate in-flight await")
assert(sessA.matches(currentEpoch: 3, currentOrigin: nil) == false)

// 5. Offline sync queue isolation + lossless migration from legacy flat JSON
let legacyVocabData = #"{"pendingUpsertTerms":["resonate","agency"],"pendingDeleteIds":["del_a1"]}"#.data(using: .utf8)!
var vocabLedger = try JSONDecoder().decode(ScopedPendingVocabSyncLedger.self, from: legacyVocabData)
assert(vocabLedger.assignLegacyIfNeeded(to: originA) == true)
assert(vocabLedger.bucket(for: originA).pendingUpsertTerms == ["resonate", "agency"])
assert(vocabLedger.bucket(for: originA).pendingDeleteIds == ["del_a1"])
assert(vocabLedger.bucket(for: originB).isEmpty, "Server A pending vocab mutations must NEVER leak into Server B!")

vocabLedger.updateBucket(for: ServerOriginGuard.localUnboundBucketKey) { $0.pendingUpsertTerms.insert("serendipity") }
assert(vocabLedger.promoteLocalUnboundUpserts(to: originB) == true)
assert(vocabLedger.bucket(for: originB).pendingUpsertTerms == ["serendipity"])
assert(vocabLedger.bucket(for: originA).pendingUpsertTerms == ["resonate", "agency"])
let reencodedVocab = try JSONEncoder().encode(vocabLedger)
let roundtripVocab = try JSONDecoder().decode(ScopedPendingVocabSyncLedger.self, from: reencodedVocab)
assert(roundtripVocab.bucket(for: originA) == vocabLedger.bucket(for: originA))
assert(roundtripVocab.bucket(for: originB) == vocabLedger.bucket(for: originB))

let legacyDeletesData = #"["art_a_1","art_a_2"]"#.data(using: .utf8)!
var deletesLedger = try JSONDecoder().decode(ScopedPendingArticleDeletes.self, from: legacyDeletesData)
assert(deletesLedger.assignLegacyIfNeeded(to: originA) == true)
assert(deletesLedger.ids(for: originA) == ["art_a_1", "art_a_2"])
assert(deletesLedger.ids(for: originB).isEmpty, "Server A pending article deletes must NEVER replay against Server B!")
deletesLedger.subtract(["art_a_1"], for: originA)
assert(deletesLedger.ids(for: originA) == ["art_a_2"])

// 6. ServerAuthStatus setup_token_required decoding + backward compatibility
let statusGateOn = try JSONDecoder().decode(
    ServerAuthStatus.self,
    from: #"{"ok":true,"initialized":false,"setup_token_required":true,"remote_mcp_url":"https://a.example.com/mcp"}"#.data(using: .utf8)!
)
assert(statusGateOn.initialized == false && statusGateOn.setupTokenRequired == true)
let statusLegacy = try JSONDecoder().decode(
    ServerAuthStatus.self,
    from: #"{"ok":true,"initialized":true}"#.data(using: .utf8)!
)
assert(statusLegacy.initialized == true && statusLegacy.setupTokenRequired == false)

// 7. Fail-Closed AnyReadAPIClient Token <-> Origin Registry & Ordering Verification
let reg = TokenOriginRegistry()
var rejectedUnbound = false
do {
    _ = try APIClientFailClosedProbe.validateRequestTarget(
        baseURL: "https://a.example.com/v1",
        path: "/articles",
        token: "ars_unbound_cold_token",
        boundOriginForToken: { reg.boundOrigin(forToken: $0) }
    )
} catch AnyReadAPIError.originMismatch {
    rejectedUnbound = true
}
assert(rejectedUnbound, "Unbound token MUST fail closed with AnyReadAPIError.originMismatch!")

// Bind via uncanonicalized legacy migration hint -> canonicalizes synchronously and allows exact origin
reg.bind(token: "ars_migrated_tok", toOrigin: "https://A.Example.COM/read/v1/")
let okTarget = try APIClientFailClosedProbe.validateRequestTarget(
    baseURL: "https://a.example.com:443/v1",
    path: "/whoami",
    token: "ars_migrated_tok",
    boundOriginForToken: { reg.boundOrigin(forToken: $0) }
)
assert(okTarget.origin == originA)

var rejectedCrossOrigin = false
do {
    _ = try APIClientFailClosedProbe.validateRequestTarget(
        baseURL: "https://b.example.com/v1",
        path: "/whoami",
        token: "ars_migrated_tok",
        boundOriginForToken: { reg.boundOrigin(forToken: $0) }
    )
} catch AnyReadAPIError.originMismatch {
    rejectedCrossOrigin = true
}
assert(rejectedCrossOrigin, "Token bound to Server A MUST fail closed against Server B!")

reg.unbind(token: "ars_migrated_tok")
var rejectedAfterLogout = false
do {
    _ = try APIClientFailClosedProbe.validateRequestTarget(
        baseURL: "https://a.example.com/v1",
        path: "/whoami",
        token: "ars_migrated_tok",
        boundOriginForToken: { reg.boundOrigin(forToken: $0) }
    )
} catch AnyReadAPIError.originMismatch {
    rejectedAfterLogout = true
}
assert(rejectedAfterLogout, "Unbound token after signOut MUST fail closed immediately!")

// 8. Per-Origin Speech Key Sync Consent (No automatic Groq/Deepgram upload on new server login)
var speechCfg = try JSONDecoder().decode(SpeechAudioConfig.self, from: Data("{}".utf8))
assert(!speechCfg.isCloudSyncAuthorized(forOrigin: originA), "Fresh or upgraded config must NOT auto-authorize speech key upload")
assert(!speechCfg.isCloudSyncAuthorized(forOrigin: originB))
assert(speechCfg.setCloudSyncAuthorized(true, forOrigin: "https://A.Example.com/v1/") == true)
assert(speechCfg.isCloudSyncAuthorized(forOrigin: originA) == true)
assert(speechCfg.isCloudSyncAuthorized(forOrigin: originB) == false, "Consent on Server A must NEVER authorize Server B!")
let encodedSpeechCfg = try JSONEncoder().encode(speechCfg)
let decodedSpeechCfg = try JSONDecoder().decode(SpeechAudioConfig.self, from: encodedSpeechCfg)
assert(decodedSpeechCfg.isCloudSyncAuthorized(forOrigin: originA) == true)
assert(decodedSpeechCfg.isCloudSyncAuthorized(forOrigin: originB) == false)

// 9. AudioDiskCache Origin Namespace Isolation
let keyA = ScopedAudioCacheProbe.scopedCacheKey(for: "art_shared_id_v2", origin: "https://A.Example.com/read/v1")
let keyA2 = ScopedAudioCacheProbe.scopedCacheKey(for: "art_shared_id_v2", origin: "https://a.example.com:443/v1")
let keyB = ScopedAudioCacheProbe.scopedCacheKey(for: "art_shared_id_v2", origin: "https://b.example.com/v1")
let keyLocal = ScopedAudioCacheProbe.scopedCacheKey(for: "local_ocr_123_v1", origin: originA)
assert(keyA == keyA2, "Equivalent canonical origins must hit the same audio cache namespace")
assert(keyA != keyB, "Identical article IDs across Server A and Server B MUST use distinct audio cache keys!")
assert(keyLocal == "local__local_ocr_123_v1")
assert(ScopedAudioCacheProbe.extractRawArticleCacheKey(fromScopedKey: keyA) == "art_shared_id_v2")
assert(ScopedAudioCacheProbe.scopedCacheKey(for: keyA, origin: nil) == keyA, "Already-scoped key must remain idempotent")

// 10. OriginLibraryDiskStore: A -> B -> A Switching, Immediate Kill After Switch & Stale Snapshot Protection
let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("anyread_disk_iso_\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: tmpRoot) }

let starterDemo = ReadArticle(
    id: "local_demo_01",
    title: "Starter Demo",
    sourcePlatform: "web",
    sourceAuthor: "AnyRead",
    publishedAt: "2026-12-01",
    submittedBy: "demo",
    paragraphs: [ArticleParagraph(id: "p0", index: 0, sentences: [ArticleSentence(id: "s0", index: 0, text: "Starter demo sentence.")])],
    wordCount: 3,
    sentenceCount: 1
)
let localOCR = ReadArticle(
    id: "local_ocr_note_1",
    title: "Offline Scanned Page",
    sourcePlatform: "photo",
    sourceAuthor: "Reader",
    publishedAt: "2026-12-05",
    submittedBy: "reader",
    paragraphs: [ArticleParagraph(id: "p0", index: 0, sentences: [ArticleSentence(id: "s0", index: 0, text: "Offline OCR stays across switches.")])],
    wordCount: 5,
    sentenceCount: 1,
    updatedAt: 1_765_000_100
)
var artA = ReadArticle(
    id: "remote_art_a1",
    title: "Server A Exclusive Essay",
    sourcePlatform: "web",
    sourceAuthor: "Alice",
    publishedAt: "2026-12-05",
    submittedBy: "claude",
    paragraphs: [ArticleParagraph(id: "p0", index: 0, sentences: [ArticleSentence(id: "s0", index: 0, text: "Server A content.")])],
    wordCount: 3,
    sentenceCount: 1,
    readProgress: 0.75,
    lastParagraphIndex: 2,
    isStarred: true,
    updatedAt: 1_765_000_500
)
let vocA = VocabItem(id: "voc_a1", term: "resonate", meaning: "引起共鸣", status: .learning, updatedAt: 1_765_000_500)

let artB = ReadArticle(
    id: "remote_art_b1",
    title: "Server B Separate Feed",
    sourcePlatform: "youtube",
    sourceAuthor: "Bob",
    publishedAt: "2026-12-05",
    submittedBy: "codex",
    paragraphs: [ArticleParagraph(id: "p0", index: 0, sentences: [ArticleSentence(id: "s0", index: 0, text: "Server B content.")])],
    wordCount: 3,
    sentenceCount: 1,
    readProgress: 0.30,
    updatedAt: 1_765_000_900
)
let vocB = VocabItem(id: "voc_b1", term: "serendipity", meaning: "意外发现珍宝的运气", status: .new, updatedAt: 1_765_000_900)

let storeAB = tmpRoot.appendingPathComponent("switch_aba", isDirectory: true)
try FileManager.default.createDirectory(at: storeAB, withIntermediateDirectories: true)
final class SeqBox {
    var value: UInt64 = 1
    func next() -> UInt64 {
        defer { value += 1 }
        return value
    }
}
let seqBox = SeqBox()

// Step 10a: Persist Server A state, switch A -> B, populate B, switch B -> A
_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeAB,
    ownerOriginKey: originA,
    articles: [artA, localOCR],
    vocabItems: [vocA],
    sequence: seqBox.next()
)
let switchedToB = OriginLibraryDiskStore.switchOriginSynchronously(
    storeDir: storeAB,
    fromOriginKey: originA,
    currentArticles: [artA, localOCR],
    currentVocabItems: [vocA],
    toOriginKey: originB,
    pendingDeletedIdsForTarget: [],
    starterArticlesProvider: { [starterDemo] },
    allocateSequence: { seqBox.next() }
)
assert(switchedToB.articles.map(\.id) == ["local_ocr_note_1"], "Server B must NOT inherit Server A remote articles; must keep local OCR")
assert(switchedToB.vocabItems.isEmpty, "Server B must start with empty vocab, isolated from Server A")

_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeAB,
    ownerOriginKey: originB,
    articles: [artB, localOCR],
    vocabItems: [vocB],
    sequence: seqBox.next()
)
let switchedBackToA = OriginLibraryDiskStore.switchOriginSynchronously(
    storeDir: storeAB,
    fromOriginKey: originB,
    currentArticles: [artB, localOCR],
    currentVocabItems: [vocB],
    toOriginKey: originA,
    pendingDeletedIdsForTarget: [],
    starterArticlesProvider: { [starterDemo] },
    allocateSequence: { seqBox.next() }
)
assert(switchedBackToA.articles.map(\.id) == ["remote_art_a1", "local_ocr_note_1"])
assert(switchedBackToA.articles.first?.readProgress == 0.75 && switchedBackToA.articles.first?.isStarred == true)
assert(switchedBackToA.vocabItems.map(\.term) == ["resonate"])

// Step 10b: Simulate SIGKILL immediately after preferences.json switched to Server B BEFORE global articles.json/vocab.json updated!
// (Currently on disk in storeAB, global articles.json/vocab.json + library_manifest.json are owned by originA!)
let recoveredOnBAfterKill = OriginLibraryDiskStore.bootstrapOrRecover(
    storeDir: storeAB,
    targetOrigin: originB,
    legacyTokenOriginHint: originA,
    pendingDeletedArticleIds: [],
    starterArticlesProvider: { [starterDemo] }
)
assert(recoveredOnBAfterKill.articles.map(\.id) == ["remote_art_b1", "local_ocr_note_1"],
       "Crash recovery on B MUST ignore A-owned articles.json and restore B's own snapshot!")
assert(recoveredOnBAfterKill.vocabItems.map(\.term) == ["serendipity"],
       "Crash recovery on B MUST ignore A-owned vocab.json and restore B's own vocab!")

// Simulate reverse SIGKILL: global files now belong to B, but preferences.json still pointed to A!
let recoveredOnAAfterKill = OriginLibraryDiskStore.bootstrapOrRecover(
    storeDir: storeAB,
    targetOrigin: originA,
    legacyTokenOriginHint: originA,
    pendingDeletedArticleIds: [],
    starterArticlesProvider: { [starterDemo] }
)
assert(recoveredOnAAfterKill.articles.map(\.id) == ["remote_art_a1", "local_ocr_note_1"],
       "Crash recovery on A MUST ignore B-owned articles.json and restore A's snapshot!")
assert(recoveredOnAAfterKill.vocabItems.map(\.term) == ["resonate"])

// Step 10c: Stale snapshot protection (1: out-of-order older async writeSequence rejected; 2: v1 stale origin_A.json vs newer articles.json)
var newerArtA = artA
newerArtA.readProgress = 0.94
newerArtA.audioRevision = 4
newerArtA.updatedAt = 1_765_009_000
_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeAB,
    ownerOriginKey: originA,
    articles: [newerArtA, localOCR],
    vocabItems: [vocA],
    sequence: 500
)
var staleAsyncArtA = artA
staleAsyncArtA.readProgress = 0.10
_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeAB,
    ownerOriginKey: originA,
    articles: [staleAsyncArtA],
    vocabItems: [],
    sequence: 499 // older async write arriving late!
)
let afterLateAsync = OriginLibraryDiskStore.bootstrapOrRecover(
    storeDir: storeAB,
    targetOrigin: originA,
    legacyTokenOriginHint: originA,
    pendingDeletedArticleIds: [],
    starterArticlesProvider: { [starterDemo] }
)
assert(afterLateAsync.articles.first?.readProgress == 0.94 && afterLateAsync.vocabItems.count == 1,
       "Older writeSequence MUST NOT overwrite newer snapshot or global mirror!")

// Legacy v1 upgrade where origin_<A>.json was stale (progress 0.10, empty vocab) while articles.json/vocab.json had progress 0.88 + vocA
let storeLegacy = tmpRoot.appendingPathComponent("legacy_v1_upgrade", isDirectory: true)
try FileManager.default.createDirectory(at: storeLegacy, withIntermediateDirectories: true)
var staleV1Art = artA
staleV1Art.readProgress = 0.10
staleV1Art.updatedAt = 1_765_000_100
let staleV1JSON = try JSONSerialization.data(withJSONObject: [
    "remoteArticles": JSONSerialization.jsonObject(with: try JSONEncoder().encode([staleV1Art])),
    "vocabItems": [],
])
try staleV1JSON.write(to: OriginLibraryDiskStore.originSnapshotURL(for: originA, in: storeLegacy))
var liveGlobalArt = artA
liveGlobalArt.readProgress = 0.88
liveGlobalArt.audioRevision = 3
liveGlobalArt.updatedAt = 1_765_002_000
try JSONEncoder().encode([liveGlobalArt, localOCR]).write(to: OriginLibraryDiskStore.articlesURL(in: storeLegacy))
try JSONEncoder().encode([vocA]).write(to: OriginLibraryDiskStore.vocabURL(in: storeLegacy))

let upgradedLegacy = OriginLibraryDiskStore.bootstrapOrRecover(
    storeDir: storeLegacy,
    targetOrigin: originA,
    legacyTokenOriginHint: originA,
    pendingDeletedArticleIds: [],
    starterArticlesProvider: { [starterDemo] }
)
assert(upgradedLegacy.articles.first?.readProgress == 0.88 && upgradedLegacy.articles.first?.audioRevision == 3,
       "Stale v1 origin snapshot MUST NOT clobber newer articles.json progress/audioRevision during upgrade!")
assert(upgradedLegacy.vocabItems.map(\.term) == ["resonate"],
       "Stale v1 origin snapshot MUST NOT clobber newer vocab.json during upgrade!")

// Step 11: Offline-to-First-Server Onboarding Vocab Promotion & Zero Cross-Server Leakage
let storeOnboard = tmpRoot.appendingPathComponent("offline_onboarding", isDirectory: true)
try FileManager.default.createDirectory(at: storeOnboard, withIntermediateDirectories: true)
let offlineWord1 = VocabItem(id: "voc_off_1", term: "ephemeral", meaning: "短暂的", status: .new, updatedAt: 1_765_010_000)
let offlineWord2 = VocabItem(id: "voc_off_2", term: "ubiquitous", meaning: "无处不在的", status: .learning, updatedAt: 1_765_010_500)
var onboardLedger = ScopedPendingVocabSyncLedger()
onboardLedger.updateBucket(for: ServerOriginGuard.localUnboundBucketKey) {
    $0.pendingUpsertTerms.insert(offlineWord1.normalizedTerm)
    $0.pendingUpsertTerms.insert(offlineWord2.normalizedTerm)
}
_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeOnboard,
    ownerOriginKey: ServerOriginGuard.localUnboundBucketKey,
    articles: [starterDemo],
    vocabItems: [offlineWord1, offlineWord2],
    sequence: seqBox.next()
)
// User types Server A URL BEFORE logging in -> handleServerBaseURLChanged switches __local__ -> originA
let preLoginA = OriginLibraryDiskStore.switchOriginSynchronously(
    storeDir: storeOnboard,
    fromOriginKey: ServerOriginGuard.localUnboundBucketKey,
    currentArticles: [starterDemo],
    currentVocabItems: [offlineWord1, offlineWord2],
    toOriginKey: originA,
    pendingDeletedIdsForTarget: [],
    starterArticlesProvider: { [starterDemo] },
    allocateSequence: { seqBox.next() }
)
assert(preLoginA.vocabItems.isEmpty, "Unauthenticated Server A preview starts empty before signInAccount consumes offline vocab")

// User completes signInAccount on Server A -> promote ledger + consume offline items from __local__ snapshot
let pendingUnboundTerms = onboardLedger.bucket(for: ServerOriginGuard.localUnboundBucketKey).pendingUpsertTerms
assert(onboardLedger.promoteLocalUnboundUpserts(to: originA) == true)
let consumedForA = OriginLibraryDiskStore.consumePromotedLocalUnboundVocab(
    normalizedTerms: pendingUnboundTerms,
    in: storeOnboard,
    allocateSequence: { seqBox.next() }
)
assert(Set(consumedForA.map(\.normalizedTerm)) == ["ephemeral", "ubiquitous"],
       "First server login MUST recover all offline vocab from __local__ snapshot for upload!")
_ = try OriginLibraryDiskStore.persistStateSynchronously(
    storeDir: storeOnboard,
    ownerOriginKey: originA,
    articles: preLoginA.articles,
    vocabItems: consumedForA,
    sequence: seqBox.next()
)
// Later switching to Server B or back to __local__ must NOT resurrect or leak consumed words
let postOnboardB = OriginLibraryDiskStore.switchOriginSynchronously(
    storeDir: storeOnboard,
    fromOriginKey: originA,
    currentArticles: preLoginA.articles,
    currentVocabItems: consumedForA,
    toOriginKey: originB,
    pendingDeletedIdsForTarget: [],
    starterArticlesProvider: { [starterDemo] },
    allocateSequence: { seqBox.next() }
)
assert(postOnboardB.vocabItems.isEmpty, "Consumed offline vocab now owned by Server A must NEVER leak to Server B")
let postOnboardLocal = OriginLibraryDiskStore.switchOriginSynchronously(
    storeDir: storeOnboard,
    fromOriginKey: originB,
    currentArticles: postOnboardB.articles,
    currentVocabItems: [],
    toOriginKey: ServerOriginGuard.localUnboundBucketKey,
    pendingDeletedIdsForTarget: [],
    starterArticlesProvider: { [starterDemo] },
    allocateSequence: { seqBox.next() }
)
assert(postOnboardLocal.vocabItems.isEmpty, "Consumed offline vocab must be removed from __local__ snapshot after promotion")

// Step 12: Offline Annotation Preservation Merge
let annServer = ReadAnnotation(id: "ann_1", articleId: "art_1", scopeType: "sentence", rangeKey: "p0_s0", kind: "translation", engineId: "deepl", sourceText: "Hello", resultText: "你好（云端）", updatedAt: 100)
let annLocalNewer = ReadAnnotation(id: "ann_1_loc", articleId: "art_1", scopeType: "sentence", rangeKey: "p0_s0", kind: "translation", engineId: "deepl", sourceText: "Hello", resultText: "你好（离线更新）", updatedAt: 200)
let annLocalOnly = ReadAnnotation(id: "ann_2_loc", articleId: "art_1", scopeType: "word", rangeKey: "p0_s0_w1", kind: "ai_explain", engineId: "openai", sourceText: "agency", resultText: "离线 AI 精讲", updatedAt: 150)
let mergedAnns = AnnotationMergeProbe.mergeAnnotationsPreservingLocal(local: [annLocalNewer, annLocalOnly], remote: [annServer])
assert(mergedAnns.count == 2)
assert(mergedAnns.first(where: { $0.rangeKey == "p0_s0" })?.resultText == "你好（离线更新）")
assert(mergedAnns.contains(where: { $0.rangeKey == "p0_s0_w1" && $0.resultText == "离线 AI 精讲" }))

print("[PASS] Swift 6 ServerOriginGuard, fail-closed API token guard, per-origin speech consent, scoped audio cache & crash-safe OriginLibraryDiskStore tests passed")
'''
    combined = "\n".join([
        fsrs_swift,
        origin_guard_swift,
        models_core,
        disk_store_swift,
        m_status.group(1),
        support_stubs,
        test_swift,
    ])
    res = subprocess.run(["swift", "-swift-version", "6", "-"], input=combined, text=True, capture_output=True)
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise SystemExit(f"ServerOriginGuard Swift 6 test failed ({res.returncode})")
    print(res.stdout.strip())


def run_node_tests() -> None:
    res = subprocess.run(
        ["node", "--test", str(ROOT / "server" / "test.mjs"), str(ROOT / "mcp" / "test.mjs")],
        cwd=str(ROOT),
        check=False,
    )
    assert res.returncode == 0, f"Node server/MCP tests failed with code {res.returncode}"
    print("[PASS] Server & MCP Node end-to-end tests passed")


def check_open_source_hygiene() -> None:
    """Verify required open-source files exist and zero private/host paths or real credentials appear."""
    for required in ("LICENSE", "THIRD_PARTY_NOTICES.md", "README.md", "Dockerfile", "docker-compose.yml"):
        assert (ROOT / required).is_file(), f"Missing open-source scaffold file: {required}"

    ci_yml = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    assert "github.event.repository.visibility == 'public'" in ci_yml, "CI must check github.event.repository.visibility"
    assert "github.repository_visibility" not in ci_yml, "Invalid github.repository_visibility expression must not be used"

    srv_pkg = json.loads((ROOT / "server" / "package.json").read_text(encoding="utf-8"))
    assert "--env-file-if-exists=.env" in srv_pkg.get("scripts", {}).get("start", ""), (
        "server/package.json start script must load .env via --env-file-if-exists=.env"
    )

    info_plist = (ROOT / "ios" / "Info.plist").read_text(encoding="utf-8")
    assert "NSAllowsLocalNetworking" in info_plist and "NSAllowsArbitraryLoads" not in info_plist, (
        "ios/Info.plist must use NSAllowsLocalNetworking without NSAllowsArbitraryLoads"
    )

    main_plist_obj = plistlib.loads((ROOT / "ios" / "Info.plist").read_bytes())
    widget_plist_obj = plistlib.loads((ROOT / "ios" / "WidgetExtension" / "Info.plist").read_bytes())
    app_ver = main_plist_obj.get("CFBundleShortVersionString")
    app_build = main_plist_obj.get("CFBundleVersion")
    assert app_ver and app_build, "Missing CFBundleShortVersionString / CFBundleVersion in ios/Info.plist"
    assert (
        widget_plist_obj.get("CFBundleShortVersionString") == app_ver
        and widget_plist_obj.get("CFBundleVersion") == app_build
    ), (
        f"WidgetExtension/Info.plist version ({widget_plist_obj.get('CFBundleShortVersionString')} / "
        f"{widget_plist_obj.get('CFBundleVersion')}) must match main app Info.plist ({app_ver} / {app_build})"
    )
    assert srv_pkg.get("version") == app_ver, (
        f"server/package.json version ({srv_pkg.get('version')}) must match ios/Info.plist ({app_ver})"
    )
    server_mjs_src = (ROOT / "server" / "server.mjs").read_text(encoding="utf-8")
    mcp_http_src = (ROOT / "server" / "mcp-http.mjs").read_text(encoding="utf-8")
    assert f"version: '{app_ver}'" in server_mjs_src, f"server/server.mjs health version must match {app_ver}"
    assert f"version: '{app_ver}'" in mcp_http_src, f"server/mcp-http.mjs MCP_SERVER_INFO version must match {app_ver}"
    project_yml = (ROOT / "ios" / "project.yml").read_text(encoding="utf-8")
    app_entitlements = (ROOT / "ios" / "AnyRead.entitlements").read_text(encoding="utf-8")
    widget_entitlements = (ROOT / "ios" / "WidgetExtension" / "AnyReadWidget.entitlements").read_text(encoding="utf-8")
    compose_yml = (ROOT / "docker-compose.yml").read_text(encoding="utf-8")
    assert "AnyReadWidgetExtension:" in project_yml and "ANYREAD_BUNDLE_ID_BASE" in project_yml, (
        "ios/project.yml must define AnyReadWidgetExtension target with parameterized ANYREAD_BUNDLE_ID_BASE"
    )
    assert "Resources/Assets.xcassets" in project_yml and "ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon" in project_yml, (
        "ios/project.yml must wire Resources/Assets.xcassets and ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon"
    )
    assert (ROOT / "ios" / "Resources" / "Assets.xcassets" / "AppIcon.appiconset" / "AppIcon.png").is_file(), (
        "Missing AppIcon.appiconset/AppIcon.png for XcodeGen builds"
    )
    assert (ROOT / "ios" / "Resources" / "AppIcon.png").is_file(), (
        "Missing ios/Resources/AppIcon.png for xtool builds"
    )
    assert "$(ANYREAD_APP_GROUP_ID)" in app_entitlements and "$(ANYREAD_APP_GROUP_ID)" in widget_entitlements, (
        "Main app and WidgetExtension entitlements must bind com.apple.security.application-groups to $(ANYREAD_APP_GROUP_ID)"
    )
    assert "READ_TRUSTED_PROXIES" in compose_yml, "docker-compose.yml must forward READ_TRUSTED_PROXIES"

    forbidden_png_chunks = {b"tEXt", b"zTXt", b"iTXt", b"eXIf", b"tIME"}
    for png_path in sorted(ROOT.rglob("*.png")):
        if any(part in {".git", ".build", "xtool", "dist", "node_modules"} for part in png_path.relative_to(ROOT).parts):
            continue
        raw_png = png_path.read_bytes()
        assert raw_png[:8] == b"\x89PNG\r\n\x1a\n", f"Invalid PNG header: {png_path}"
        pos = 8
        while pos + 8 <= len(raw_png):
            clen = int.from_bytes(raw_png[pos:pos + 4], "big")
            ctype = raw_png[pos + 4:pos + 8]
            assert ctype not in forbidden_png_chunks, f"Metadata chunk {ctype!r} found in {png_path.relative_to(ROOT)}"
            pos += 12 + clen
            if ctype == b"IEND":
                break

    secret_re = re.compile(
        r"(sk-[A-Za-z0-9_-]{20,}|gsk_[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{30,}|BEGIN [A-Z ]*PRIVATE KEY|ghp_[A-Za-z0-9]{20,})"
    )
    local_path_re = re.compile(r"(?i)(/srv/apps/|[A-Z]:\\\\Users\\\\|[A-Z]:/work/ai/)")
    sibling_or_internal_re = re.compile(r"(?i)(\banylisten\b|\banywatch\b|\banyops\b|silverbullet|t3[- ]code)")
    skip_dirs = {".git", ".build", ".bsp", "xtool", "dist", "node_modules", "cache", "data"}
    binary_exts = {".sqlite", ".png", ".jpg", ".jpeg", ".gif", ".ico", ".ipa", ".m4a", ".mp3"}

    checked = 0
    for cur_root, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = sorted(d for d in dirnames if d not in skip_dirs)
        for fname in sorted(filenames):
            p = Path(cur_root) / fname
            if p.is_symlink():
                continue
            if p.suffix.lower() in binary_exts:
                continue
            text = p.read_text(encoding="utf-8")
            assert not secret_re.search(text), f"Potential secret pattern found in {p.relative_to(ROOT)}"
            if p.resolve() != Path(__file__).resolve():
                assert not local_path_re.search(text), f"Private host/workstation path found in {p.relative_to(ROOT)}"
                assert not sibling_or_internal_re.search(text), f"Internal sibling/tool reference found in {p.relative_to(ROOT)}"
            checked += 1

    print(f"[PASS] Open-source hygiene & secret scan verified across {checked} text files")


def main() -> None:
    check_open_source_hygiene()
    check_dictionary()
    check_vendor_diagnostics_integrity()
    check_swift_static_hygiene()
    check_app_update_policy()
    check_app_diagnostics_swift6()
    check_fsrs_vocab_and_widget_swift6()
    check_ocr_and_inflection_swift6()
    check_audio_alignment_chunker_cache_and_player_swift6()
    check_server_origin_guard_and_sync_isolation_swift6()
    run_node_tests()
    print("[ALL PASS] Any Read offline verification suite succeeded.")


if __name__ == "__main__":
    main()

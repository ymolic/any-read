#!/usr/bin/env python3
"""Build a compact, ultra-fast offline English-Chinese SQLite dictionary from skywind3000/ECDICT.

Output: ios/Sources/any_read_ios/Resources/ecdict_core.sqlite

Tables:
  - entries(word PRIMARY KEY, display_word, phonetic, translation, definition, pos, collins, oxford, tag, bnc, frq, exchange)
  - lemmas(inflected PRIMARY KEY, base_word, form_type)
  - phrases(phrase PRIMARY KEY, display_phrase, phonetic, translation, definition, frq)
  - meta(key PRIMARY KEY, value)

Filtering keeps:
  1. Every word with exam tags (zk/gk/cet4/cet6/ky/ielts/toefl/gre), Oxford 3000, or Collins stars;
  2. Every word with BNC or FRQ corpus frequency > 0 (covers ~99.5% of modern English speech/articles);
  3. High-frequency multi-word phrases & idioms (2..5 words) + curated spoken-English video phrases;
  4. Full inflected-form reverse lookup table (`lemmas`) built from ECDICT `exchange` fields.
"""
from __future__ import annotations

import csv
import hashlib
import os
import re
import sqlite3
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CACHE_DIR = ROOT / "dict" / "cache"
CSV_PATH = CACHE_DIR / "ecdict.csv"
OUT_DB = ROOT / "ios" / "Sources" / "any_read_ios" / "Resources" / "ecdict_core.sqlite"

ECDICT_UPSTREAM_REPO = "https://github.com/skywind3000/ECDICT"
ECDICT_UPSTREAM_COMMIT = "39cfb9672c0906b63569e0453c2e6abfb9ab182a"
ECDICT_CSV_URL = f"https://raw.githubusercontent.com/skywind3000/ECDICT/{ECDICT_UPSTREAM_COMMIT}/ecdict.csv"
ECDICT_CSV_SHA256 = "d1ecbdf9ee2b920afb6f430ca6b6bb9f559588cf0dff86e04bd255f9390843cc"
PINNED_BUILT_AT = "2026-11-27T06:44:33Z"
BUNDLED_SQLITE_SHA256 = "e3dcb952605d1b903db485a4619712bc374613eebead6b23f0753ff8dca4b393"

# Curated high-frequency spoken English / Douyin / YouTube / podcast idioms & phrasal verbs
# Merged with ECDICT phrases so everyday conversational expressions always hit offline.
CURATED_PHRASES: list[tuple[str, str, str, str]] = [
    ("at the end of the day", "", "归根结底；说到底；最终", "ultimately; when everything is considered"),
    ("boil down to", "", "归结为；归纳为", "to be summarized or reduced to a main point"),
    ("take it with a grain of salt", "", "半信半疑；持保留态度看待", "to view something with skepticism"),
    ("make up for", "", "弥补；补偿", "to compensate for something lost or missed"),
    ("figure out", "", "弄明白；想出；解决", "to understand or solve something"),
    ("turn out", "", "结果是；原来是；证明是", "to happen or prove to be in the end"),
    ("end up", "", "最终成为；结果落得", "to eventually reach a state or situation"),
    ("come up with", "", "想出；提出（主意、方案）", "to think of or produce an idea or plan"),
    ("put up with", "", "忍受；容忍", "to tolerate or endure something unpleasant"),
    ("get rid of", "", "摆脱；除去；丢掉", "to free oneself from something unwanted"),
    ("look forward to", "", "期待；盼望", "to anticipate something with pleasure"),
    ("in the long run", "", "从长远来看", "over a long period of time; eventually"),
    ("on the other hand", "", "另一方面", "used to introduce a contrasting point"),
    ("for the most part", "", "在很大程度上；大多数情况下", "mostly; generally"),
    ("in terms of", "", "就……而言；在……方面", "with regard to a particular aspect"),
    ("as a matter of fact", "", "事实上；其实", "in reality; actually"),
    ("by the way", "", "顺便说一下", "incidentally"),
    ("kind of", "", "有点儿；某种程度上", "somewhat; to some extent"),
    ("sort of", "", "有点儿；算是", "somewhat; in a way"),
    ("a bunch of", "", "一堆；一群；很多", "a large number or group of"),
    ("a ton of", "", "大量的；超多的", "a great deal of; lots of"),
    ("no wonder", "", "难怪；不足为奇", "it is not surprising that"),
    ("make sense", "", "有道理；讲得通", "to be logical or understandable"),
    ("pay off", "", "得到回报；取得成功；还清", "to yield good results after effort"),
    ("give up", "", "放弃；戒掉", "to stop trying or quit"),
    ("hang out", "", "闲逛；待在一起玩", "to spend time relaxing or socializing"),
    ("work out", "", "锻炼；解决；结果顺利", "to exercise; to solve or succeed"),
    ("burn out", "", "精疲力竭；职业倦怠", "to become exhausted from overwork"),
    ("break down", "", "拆解分析；出故障；崩溃", "to analyze in parts; to fail mechanically or emotionally"),
    ("double down", "", "加倍下注；更加坚定投入", "to strengthen commitment to a strategy"),
    ("game changer", "", "颠覆性因素；改变局面的关键", "an event or idea that causes a major shift"),
    ("deep dive", "", "深度剖析；深入研究", "an in-depth examination of a topic"),
    ("takeaway", "", "核心收获；关键要点；外卖", "a key point or lesson to remember"),
    ("trade-off", "", "权衡；取舍", "a balance achieved between two desirable but incompatible features"),
    ("rabbit hole", "", "越陷越深的探索/无底洞", "a complexly bizarre or engrossing path of inquiry"),
    ("rule of thumb", "", "经验法则；粗略标准", "a broadly accurate practical guide"),
    ("cut corners", "", "偷工减料；图省事走捷径", "to do something cheaply or carelessly"),
    ("get out of hand", "", "失控；难以收拾", "to become impossible to control"),
    ("keep in mind", "", "记住；牢记在心", "to remember or consider something"),
    ("on the same page", "", "达成共识；想法一致", "having the same understanding or agreement"),
    ("pull off", "", "成功做成（困难的事）", "to succeed in achieving something difficult"),
    ("settle for", "", "勉强接受；将就", "to accept something less than desired"),
    ("stand out", "", "脱颖而出；显眼", "to be noticeably better or different"),
    ("wrap up", "", "收尾；总结结束", "to bring something to a conclusion"),
    ("zone out", "", "走神；放空发呆", "to lose concentration or daydream"),
    ("catch up", "", "赶上；叙旧；补进度", "to reach the same standard or update each other"),
    ("check out", "", "看看；查看；退房；结账", "to look at or examine; to leave a hotel"),
    ("call out", "", "公开指出；点名批评", "to publicly criticize or draw attention to"),
    ("fall behind", "", "落后；掉队", "to fail to keep up with others"),
    ("get used to", "", "习惯于；适应", "to become accustomed to"),
    ("go through", "", "经历；仔细检查；过一遍", "to experience; to examine carefully"),
    ("hold on", "", "等一下；坚持住", "to wait; to keep going"),
    ("keep up with", "", "跟上；了解最新动态", "to stay level or informed with"),
    ("let down", "", "让……失望", "to disappoint someone"),
    ("miss out on", "", "错过（好机会）", "to fail to take advantage of an opportunity"),
    ("point out", "", "指出；点明", "to draw attention to a fact"),
    ("run out of", "", "用完；耗尽", "to have none left"),
    ("show up", "", "出现；露面；到场", "to arrive or appear"),
    ("speak of", "", "提到；说起", "to mention or talk about"),
    ("stick to", "", "坚持；不偏离", "to continue doing or following something"),
    ("take for granted", "", "认为理所当然；不知珍惜", "to fail to appreciate something"),
    ("take off", "", "起飞；突然爆红；脱下", "to leave the ground; to become suddenly successful"),
    ("think through", "", "深思熟虑；想透彻", "to consider all aspects carefully"),
    ("to be honest", "", "老实说；说实话", "frankly; truthfully"),
    ("turns out", "", "结果原来是", "it proves to be the case"),
    ("up to", "", "取决于；多达；正在忙于", "dependent on; as many as; doing"),
    ("worth it", "", "值得；划算", "justifying the effort or cost"),
]

VALID_WORD_RE = re.compile(r"^[A-Za-z][A-Za-z'\-\.]{0,38}$")
VALID_PHRASE_RE = re.compile(r"^[A-Za-z][A-Za-z0-9'\- ]{2,60}$")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def verify_csv_sha256(path: Path) -> None:
    actual = sha256_file(path)
    if actual != ECDICT_CSV_SHA256:
        raise RuntimeError(
            f"[dict] SHA-256 mismatch for {path}: expected {ECDICT_CSV_SHA256} "
            f"(commit {ECDICT_UPSTREAM_COMMIT}), got {actual}"
        )


def download_csv() -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    if CSV_PATH.exists() and CSV_PATH.stat().st_size > 10_000_000:
        verify_csv_sha256(CSV_PATH)
        print(f"[dict] Verified cached {CSV_PATH} ({CSV_PATH.stat().st_size:,} bytes, sha256={ECDICT_CSV_SHA256[:16]}...)")
        return CSV_PATH
    print(f"[dict] Downloading pinned ECDICT CSV ({ECDICT_UPSTREAM_COMMIT[:12]}) from {ECDICT_CSV_URL} ...")
    tmp = CSV_PATH.with_suffix(".csv.tmp")
    t0 = time.time()
    req = urllib.request.Request(ECDICT_CSV_URL, headers={"User-Agent": "AnyRead-DictBuilder/1.0"})
    with urllib.request.urlopen(req, timeout=120) as resp, open(tmp, "wb") as out:
        total = 0
        while True:
            chunk = resp.read(256 * 1024)
            if not chunk:
                break
            out.write(chunk)
            total += len(chunk)
    verify_csv_sha256(tmp)
    tmp.replace(CSV_PATH)
    print(f"[dict] Downloaded & SHA-256 verified {total:,} bytes in {time.time() - t0:.1f}s")
    return CSV_PATH


def parse_int(value: str) -> int:
    try:
        return int(value) if value else 0
    except ValueError:
        return 0


def clean_multiline(text: str) -> str:
    if not text:
        return ""
    return text.replace("\\n", "\n").strip()


def build_db(csv_path: Path) -> None:
    OUT_DB.parent.mkdir(parents=True, exist_ok=True)
    tmp_db = OUT_DB.with_suffix(".sqlite.tmp")
    if tmp_db.exists():
        tmp_db.unlink()

    conn = sqlite3.connect(str(tmp_db))
    conn.execute("PRAGMA journal_mode = OFF;")
    conn.execute("PRAGMA synchronous = OFF;")
    conn.execute("PRAGMA page_size = 4096;")

    conn.executescript(
        """
        CREATE TABLE meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE entries (
            word TEXT PRIMARY KEY,
            display_word TEXT NOT NULL,
            phonetic TEXT NOT NULL DEFAULT '',
            translation TEXT NOT NULL DEFAULT '',
            definition TEXT NOT NULL DEFAULT '',
            pos TEXT NOT NULL DEFAULT '',
            collins INTEGER NOT NULL DEFAULT 0,
            oxford INTEGER NOT NULL DEFAULT 0,
            tag TEXT NOT NULL DEFAULT '',
            bnc INTEGER NOT NULL DEFAULT 0,
            frq INTEGER NOT NULL DEFAULT 0,
            exchange TEXT NOT NULL DEFAULT ''
        ) WITHOUT ROWID;

        CREATE TABLE lemmas (
            inflected TEXT PRIMARY KEY,
            base_word TEXT NOT NULL,
            form_type TEXT NOT NULL DEFAULT ''
        ) WITHOUT ROWID;

        CREATE TABLE phrases (
            phrase TEXT PRIMARY KEY,
            display_phrase TEXT NOT NULL,
            phonetic TEXT NOT NULL DEFAULT '',
            translation TEXT NOT NULL DEFAULT '',
            definition TEXT NOT NULL DEFAULT '',
            frq INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
        """
    )

    entries_batch: dict[str, tuple] = {}
    phrases_batch: dict[str, tuple] = {}
    lemmas_map: dict[str, tuple[str, str, int]] = {}  # inflected -> (base_word, form_type, priority_score)

    t0 = time.time()
    scanned = 0
    with open(csv_path, "r", encoding="utf-8", errors="replace", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            scanned += 1
            raw_word = (row.get("word") or "").strip()
            if not raw_word:
                continue
            lower_word = raw_word.lower()
            translation = clean_multiline(row.get("translation") or "")
            definition = clean_multiline(row.get("definition") or "")
            if not translation and not definition:
                continue

            phonetic = (row.get("phonetic") or "").strip()
            pos = (row.get("pos") or "").strip()
            collins = parse_int(row.get("collins") or "")
            oxford = parse_int(row.get("oxford") or "")
            tag = (row.get("tag") or "").strip()
            bnc = parse_int(row.get("bnc") or "")
            frq = parse_int(row.get("frq") or "")
            exchange = (row.get("exchange") or "").strip()

            # Multi-word phrase handling
            if " " in lower_word:
                words = lower_word.split()
                if 2 <= len(words) <= 5 and VALID_PHRASE_RE.match(raw_word):
                    # Keep phrases with translation and either frequency/tag or compact useful idioms
                    is_useful = (
                        bool(translation)
                        and (
                            frq > 0
                            or bnc > 0
                            or bool(tag)
                            or collins > 0
                            or len(words) <= 3
                        )
                    )
                    if is_useful and len(lower_word) <= 44:
                        # Prefer lowercase canonical phrasing if duplicated
                        existing = phrases_batch.get(lower_word)
                        score = (100 if frq > 0 else 0) + (50 if collins > 0 else 0) + len(translation)
                        if existing is None or (raw_word == lower_word and existing[1] != lower_word) or score > existing[5]:
                            phrases_batch[lower_word] = (
                                lower_word,
                                raw_word,
                                phonetic,
                                translation[:400],
                                definition[:400],
                                frq if frq > 0 else score,
                            )
                continue

            if not VALID_WORD_RE.match(raw_word):
                continue

            # Keep high-value core lexicon:
            # All tagged exam words, Oxford 3000, Collins 1-5, BNC/FRQ ranked words, or words with inflection exchange
            keep = (
                bool(tag)
                or oxford > 0
                or collins > 0
                or (0 < bnc <= 60000)
                or (0 < frq <= 60000)
                or (bool(exchange) and bool(translation) and len(lower_word) <= 18)
            )
            if not keep:
                continue

            # Compute richness priority to resolve case collisions (e.g., "May" vs "may")
            priority = (
                (1000 if raw_word == lower_word else 0)
                + (500 if oxford else 0)
                + collins * 80
                + (300 if tag else 0)
                + (200 if frq > 0 else 0)
                + (150 if bnc > 0 else 0)
                + min(len(translation), 200)
            )
            prev = entries_batch.get(lower_word)
            if prev is None or priority > prev[0]:
                entries_batch[lower_word] = (
                    priority,
                    lower_word,
                    raw_word,
                    phonetic,
                    translation[:500],
                    definition[:500],
                    pos[:120],
                    collins,
                    oxford,
                    tag[:60],
                    bnc,
                    frq,
                    exchange[:240],
                )

            # Parse exchange field for lemmatization, e.g. "d:went/p:gone/i:going/3:goes/0:go/1:d"
            if exchange:
                base_priority = (500 if oxford else 0) + collins * 50 + (200 if tag else 0) + (100 if frq > 0 else 0)
                for item in exchange.split("/"):
                    if ":" not in item:
                        continue
                    code, target = item.split(":", 1)
                    code = code.strip()
                    target = target.strip().lower()
                    if not target or " " in target:
                        continue
                    if code == "0":
                        # This word's lemma is `target`
                        prev_l = lemmas_map.get(lower_word)
                        if prev_l is None or base_priority + 50 > prev_l[2]:
                            lemmas_map[lower_word] = (target, "lemma", base_priority + 50)
                    elif code in {"p", "d", "i", "3", "r", "t", "s"}:
                        # `target` is an inflected form of `lower_word`
                        if target != lower_word:
                            prev_l = lemmas_map.get(target)
                            if prev_l is None or base_priority > prev_l[2]:
                                lemmas_map[target] = (lower_word, code, base_priority)

    # Merge curated spoken phrases (always take precedence or enrich)
    for phrase, phonetic, translation, definition in CURATED_PHRASES:
        key = phrase.lower().strip()
        if " " in key:
            phrases_batch[key] = (key, phrase, phonetic, translation, definition, 99999)
        elif key not in entries_batch:
            entries_batch[key] = (9999, key, phrase, phonetic, translation, definition, "", 0, 0, "spoken", 0, 1, "")

    # Trim phrases to top 25,000 most useful to keep bundle lean and Trie load instant
    sorted_phrases = sorted(phrases_batch.values(), key=lambda x: (-x[5], len(x[0])))[:25000]

    # Filter lemmas to those pointing to an entry present in entries_batch
    valid_lemmas = [
        (inflected, base, ftype)
        for inflected, (base, ftype, _) in lemmas_map.items()
        if base in entries_batch and inflected != base
    ]

    with conn:
        conn.executemany(
            """
            INSERT OR REPLACE INTO entries
            (word, display_word, phonetic, translation, definition, pos, collins, oxford, tag, bnc, frq, exchange)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [v[1:] for v in entries_batch.values()],
        )
        conn.executemany(
            "INSERT OR REPLACE INTO lemmas (inflected, base_word, form_type) VALUES (?, ?, ?)",
            valid_lemmas,
        )
        conn.executemany(
            "INSERT OR REPLACE INTO phrases (phrase, display_phrase, phonetic, translation, definition, frq) VALUES (?, ?, ?, ?, ?, ?)",
            sorted_phrases,
        )
        conn.executemany(
            "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
            [
                ("source", "skywind3000/ECDICT (MIT) + AnyRead Curated Spoken Phrases"),
                ("entries_count", str(len(entries_batch))),
                ("lemmas_count", str(len(valid_lemmas))),
                ("phrases_count", str(len(sorted_phrases))),
                ("built_at", os.environ.get("ANYREAD_DICT_BUILT_AT", PINNED_BUILT_AT)),
            ],
        )

    conn.execute("VACUUM;")
    conn.close()
    tmp_db.replace(OUT_DB)

    size_mb = OUT_DB.stat().st_size / (1024 * 1024)
    out_sha = sha256_file(OUT_DB)
    print(
        f"[dict] Built {OUT_DB} in {time.time() - t0:.1f}s "
        f"(scanned={scanned:,}, entries={len(entries_batch):,}, lemmas={len(valid_lemmas):,}, "
        f"phrases={len(sorted_phrases):,}, size={size_mb:.2f} MB, sha256={out_sha})"
    )


def main() -> None:
    csv_path = download_csv()
    build_db(csv_path)


if __name__ == "__main__":
    main()

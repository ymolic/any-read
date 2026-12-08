#!/usr/bin/env python3
"""Package built Any Read .app (and any nested PlugIns/*.appex) into a standards-compliant Unix IPA (run inside WSL/Linux)."""
from datetime import datetime
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "ios" / "xtool" / "any_read_ios.app"
OUT_DIR = ROOT / "dist"


def make_entry(path: str, mode: int, directory: bool = False) -> zipfile.ZipInfo:
    info = zipfile.ZipInfo(path, date_time=datetime.now().timetuple()[:6])
    info.create_system = 3
    info.external_attr = (mode | (0o040000 if directory else 0o100000)) << 16
    if directory:
        info.external_attr |= 0x10
    info.compress_type = zipfile.ZIP_DEFLATED
    return info


def _collect_framework_executables(bundle_dir: Path, executables: set[Path]) -> None:
    frameworks_dir = bundle_dir / "Frameworks"
    if not frameworks_dir.is_dir():
        return
    for fw in sorted(frameworks_dir.glob("*.framework")):
        info_file = fw / "Info.plist"
        fw_exe = None
        if info_file.is_file():
            fw_info = plistlib.loads(info_file.read_bytes())
            fw_exe = fw_info.get("CFBundleExecutable")
        candidate = fw / (fw_exe if fw_exe else fw.stem)
        if candidate.is_file():
            executables.add(candidate.resolve())


def discover_executable_paths(app_dir: Path) -> set[Path]:
    executables: set[Path] = set()
    main_info = plistlib.loads((app_dir / "Info.plist").read_bytes())
    main_exe = main_info.get("CFBundleExecutable")
    if main_exe:
        executables.add((app_dir / main_exe).resolve())
    _collect_framework_executables(app_dir, executables)

    plugins_dir = app_dir / "PlugIns"
    if plugins_dir.is_dir():
        for appex in sorted(plugins_dir.glob("*.appex")):
            info_file = appex / "Info.plist"
            if info_file.is_file():
                ext_info = plistlib.loads(info_file.read_bytes())
                ext_exe = ext_info.get("CFBundleExecutable")
                if ext_exe:
                    executables.add((appex / ext_exe).resolve())
            _collect_framework_executables(appex, executables)
    return executables


def main() -> None:
    if os.name == "nt":
        raise SystemExit("Please run inside WSL/Linux to preserve Unix executable bits in IPA.")
    parser = argparse.ArgumentParser(description="Package Any Read IPA")
    parser.add_argument("--out", default=None, help="Output IPA path (defaults to dist/AnyRead-<ver>-build<N>.ipa)")
    parser.add_argument("--expected-bundle-id", default=None, help="Optional bundle identifier assertion")
    args = parser.parse_args()

    if not APP.is_dir():
        raise SystemExit(f"App bundle not found: {APP}. Run `xtool dev build` in ios/ first.")

    info = plistlib.loads((APP / "Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    build = info["CFBundleVersion"]
    bundle_id = str(info.get("CFBundleIdentifier") or "").strip()
    assert bundle_id, "Missing CFBundleIdentifier in built Info.plist"
    if args.expected_bundle_id:
        assert bundle_id == args.expected_bundle_id, f"Unexpected bundleID: {bundle_id} != {args.expected_bundle_id}"

    exec_paths = discover_executable_paths(APP)

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    target = Path(args.out) if args.out else OUT_DIR / f"AnyRead-{version}-build{build}.ipa"
    target.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.NamedTemporaryFile(dir=target.parent, suffix=".ipa.tmp", delete=False) as tf:
        tmp = Path(tf.name)
    try:
        with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
            zf.writestr(make_entry("Payload/", 0o755, True), b"", compresslevel=9)
            zf.writestr(make_entry(f"Payload/{APP.name}/", 0o755, True), b"", compresslevel=9)
            for p in sorted(APP.rglob("*")):
                assert not p.is_symlink(), f"Unexpected symlink in app bundle: {p}"
                rel = f"Payload/{APP.name}/{p.relative_to(APP).as_posix()}"
                if p.is_dir():
                    zf.writestr(make_entry(rel + "/", 0o755, True), b"", compresslevel=9)
                else:
                    is_exec = p.resolve() in exec_paths or p.suffix in {".dylib"}
                    file_mode = 0o755 if is_exec else 0o644
                    zf.writestr(make_entry(rel, file_mode), p.read_bytes(), compresslevel=9)
        with zipfile.ZipFile(tmp) as zf:
            assert zf.testzip() is None, "ZIP CRC check failed"
            for exec_path in exec_paths:
                rel_exec = f"Payload/{APP.name}/{exec_path.relative_to(APP.resolve()).as_posix()}"
                exe_info = zf.getinfo(rel_exec)
                assert (exe_info.external_attr >> 16) & 0o111, f"Executable permission missing on {rel_exec}"
        tmp.replace(target)
    finally:
        if tmp.exists():
            tmp.unlink()

    raw = target.read_bytes()
    print(json.dumps({
        "ipa": str(target),
        "version": version,
        "build": build,
        "bytes": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
    }, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()

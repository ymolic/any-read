"""Generate Any Read app icons (1024x1024 & 512x512 PNG) from the 4K master.

Source design: assets/AnyRead_4096.png (monochrome Any family, full-bleed opaque RGB square).
"""
from pathlib import Path
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "assets" / "AnyRead_4096.png"
RES = ROOT / "ios" / "Resources"


def save_resized(size: int, dst: Path) -> None:
    with Image.open(SRC) as im:
        icc = im.info.get("icc_profile")
        out = im.convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
        kwargs = {"optimize": True}
        if icc:
            kwargs["icc_profile"] = icc
        out.save(dst, "PNG", **kwargs)
    print(f"Generated {dst} ({dst.stat().st_size:,} bytes, {size}x{size})")


def main() -> None:
    if not SRC.is_file():
        raise SystemExit(f"Missing 4K master icon: {SRC}")
    RES.mkdir(parents=True, exist_ok=True)
    save_resized(1024, RES / "AppIcon.png")
    save_resized(512, RES / "AppIcon-512.png")


if __name__ == "__main__":
    main()

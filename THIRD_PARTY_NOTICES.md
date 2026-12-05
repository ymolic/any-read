# Third-Party Notices

Any Read incorporates or interacts with the following open-source data, first-party vendored modules, and optional external runtime binaries:

---

## 1. ECDICT (`skywind3000/ECDICT`)

- **Used in**: `ios/Sources/any_read_ios/Resources/ecdict_core.sqlite` (generated reproducibly by `dict/build_ecdict.py`)
- **Upstream**: https://github.com/skywind3000/ECDICT
- **Pinned Upstream Commit**: `39cfb9672c0906b63569e0453c2e6abfb9ab182a`
- **Pinned `ecdict.csv` SHA-256**: `d1ecbdf9ee2b920afb6f430ca6b6bb9f559588cf0dff86e04bd255f9390843cc`
- **Bundled `ecdict_core.sqlite` SHA-256**: `e3dcb952605d1b903db485a4619712bc374613eebead6b23f0753ff8dca4b393`
- **License**: MIT License
- **Trademark & Content Disclaimer**: Word definitions, Chinese glosses, and lemmatization mappings in `ecdict_core.sqlite` are derived solely from the MIT-licensed `skywind3000/ECDICT` dataset and Any Read's original spoken-phrase table. Numeric frequency/tier indicators (`collins` 0–5, `oxford` 0/1, exam tags) are statistical metadata fields from ECDICT and contain no proprietary dictionary text or example sentences. Any Read is an independent open-source project and is not affiliated with, endorsed by, or sponsored by HarperCollins Publishers, Oxford University Press, or any other dictionary publisher.

```text
The MIT License (MIT)

Copyright (c) 2016 skywind3000

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 2. Vendored Swift Package: `AnyDiagnostics`

- **Location**: `ios/Vendor/AnyDiagnostics` (integrity-pinned in `ios/Vendor/AnyDiagnostics/UPSTREAM.json`)
- **Copyright**: Copyright (c) 2026 ymolic and Any Read contributors
- **License**: MIT License (see `ios/Vendor/AnyDiagnostics/LICENSE`)

---

## 3. Optional External Runtime Binaries (`ffmpeg` / `ffprobe`)

- **Used by**: `server/speech-pipeline.mjs` and `mcp/server.mjs` (invoked solely as external OS subprocesses when installed on the host or inside the optional Docker image for audio track extraction and chunk concatenation; no FFmpeg source or binary is linked into Any Read).
- **Upstream**: https://ffmpeg.org/
- **Container Image Note**: The optional `Dockerfile` (`FROM node:24-bookworm-slim`) installs Debian's packaged `ffmpeg` and `ca-certificates` at image build time under their respective upstream Debian/LGPL/GPL distribution terms.

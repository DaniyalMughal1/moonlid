# Third-party notices: Moonlid

Moonlid is a modified version of MeowDisplay, distributed under the same
license: the GNU General Public License v3.0 (see `LICENSE`). It was first
developed in December 2026 under the working name "Skydive Remote", which
still appears in some internal names (`SkydiveKit/`, `Mac/Skydive*.swift`,
`iOS/Skydive*.swift`). The additions (those files, `MacRecoveryAgent/`,
`tools/`, `scripts/install.sh` and the marked hooks in upstream files) are
released under GPL-3.0 as part of this modified work.

**Modification notice (GPL-3.0 section 5a):** this program was modified
from MeowDisplay v2.2.0 (commit `6287a6002a3dda7fa28cac510231db3f6317e9fb`)
between 15 and 16 December 2026: agent controls, live speech, availability,
closed-lid screen handling, a recovery helper, a frame-rate cap, the
Moonlid name and icons, an installer, and the removal of upstream's update
feed, release automation and support links.

## MeowDisplay

- Source: <https://github.com/raiseCatError/meowdisplay>
- Version: v2.2.0, commit `6287a6002a3dda7fa28cac510231db3f6317e9fb`
- License: GNU General Public License v3.0 (`LICENSE`, unchanged)
- Modified for Moonlid, December 2026. The changed upstream files are
  listed in `SKYDIVE_SETUP.md` §8, the main hooks are marked
  `Skydive Remote` in the source, and comparing this tree with MeowDisplay
  v2.2.0 shows every change. Upstream's README was replaced by Moonlid's;
  its credits, license and technical documents are kept.
- MeowDisplay builds on [OpenDisplay](https://github.com/peetzweg/opendisplay)
  by Philip Poloczek (see `LICENSE` and the in-app acknowledgements).

## Insomnia

- Source: <https://github.com/krishhgg/Insomnia>
- Version: commit `3f474ff22e25d32d1789b0d23784551a225d5040`
- Used in: `SkydiveKit/Sources/SkydiveMac/DisplayPower.swift`, adapted from
  `DisplayPower.swift` and `BrightnessSampler.swift`. Insomnia's lid, sampling
  and recovery ideas also inform `BlackoutPlanner` and `OwnedChangeJournal`
  (a new implementation, not copied code).
- License: MIT. The full notice follows and is also kept at the top of
  `DisplayPower.swift`.

```
MIT License

Copyright (c) 2026 Krish Garg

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

## Freefall

- Source: <https://github.com/walidboulanouar/freefall>
- Version: 0.2.0, commit `a6bd2ef7f8ec3f9546e16b10a73d0e1864678286`
- Used as: a built-in agent. Moonlid runs Freefall's own programs
  unchanged as separate processes (`freefall serve`, its Swift
  `freefall-client` executor and `freefall mcp`) and talks to them over
  loopback and stdio. No Freefall source is copied into this repository.
  `SkydiveKit/Sources/SkydiveAgents/Freefall/FreefallPlan.swift` contains a
  short launcher script, written for this fork, that imports Freefall's MCP
  module and replaces one class so the bridge refuses to run without the
  executor (`FreefallBridgeShim`).
- Bundled: the Mac app carries Freefall's programs, unmodified, in
  `Contents/Resources/Freefall`, built by `scripts/bundle-freefall.sh` with
  Freefall's own packager. The bundle carries Freefall's `LICENSE`, a
  `NOTICE.txt` pointing to the rest, the CPython license
  (`python/lib/python3.13/LICENSE.txt`), each package's own license files in
  its `.dist-info` folder, and Freefall's `manifest.json` listing every
  package with its SHA-256. The app's Embed Freefall step re-signs the
  binaries with the build's identity; their contents aren't changed.
  `scripts/bench-freefall-model.py` imports Freefall's modules to measure a
  model and copies no Freefall source.
- Approvals: Moonlid's own relay (`FreefallApprovalRelay.swift`) sits
  between Freefall's executor and its service and answers Freefall's
  `confirm.request` with `confirm.reply` on the owner's behalf. It speaks
  Freefall's protocol and changes no Freefall program.
- License: MIT. The full notice:

```
MIT License

Copyright (c) 2026 Freefall contributors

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

### Freefall's Python packages (pinned in its `pyproject.toml`)

Licenses as each installed package declares them (read from the package
metadata in the reviewed checkout's environment):

| Package | Version | License |
|---|---|---|
| mcp | 1.30.0 | MIT |
| annotated-types, attrs, httpx-sse, jsonschema, jsonschema-specifications, pydantic, pydantic-core, pydantic-settings, pyjwt, referencing, rpds-py, typing-inspection, anyio, h11, mss | pinned | MIT |
| cffi | 2.1.1 | MIT-0 |
| pycparser, click, python-dotenv, sse-starlette, starlette, uvicorn, httpx, httpcore, idna | pinned | BSD-3-Clause |
| websockets | 15.0.1 | BSD |
| cryptography | 51.0.1 | Apache-2.0 OR BSD-3-Clause |
| python-multipart, python-socks, msgpack | pinned | Apache-2.0 |
| certifi | 2026.11.20 | **MPL-2.0** (file-level copyleft: ship its source or a link to it) |
| typing-extensions | 4.16.0 | PSF-2.0 |
| pillow | 13.0.0 | MIT-CMU |
| pyobjc-core and the pyobjc frameworks (Cocoa, Quartz, ScreenCaptureKit, ApplicationServices, AVFoundation, CoreMedia, CoreAudio, CoreText) | 13.1 | MIT (only the Cocoa package carries the license file, `pyobjc_framework_cocoa-13.1.dist-info/licenses/LICENSE.txt`; the same MIT text covers pyobjc-core and the other framework packages) |

Also bundled, because Freefall's packager installs its local speech-to-text
extra (this app transcribes with Apple's on-device recognizer instead, so
they're carried but not used). Licenses read from each package's metadata in
the bundle:

| Package | Version | License |
|---|---|---|
| onnxruntime | 1.23.2 | MIT (its `LICENSE` and `ThirdPartyNotices.txt` are in the package folder) |
| onnx-asr | 0.13.0 | MIT |
| numpy | 2.5.5 | BSD-3-Clause AND 0BSD AND MIT AND Zlib AND CC0-1.0 |
| sympy | 1.14.0 | BSD |
| mpmath | 1.3.0 | BSD |
| protobuf | 7.37.0 | BSD-3-Clause |
| flatbuffers | 26.12.11 | Apache-2.0 |
| packaging | 26.4 | Apache-2.0 OR BSD-2-Clause |
| coloredlogs, humanfriendly | 15.0.1, 10.1 | MIT |

Not bundled: Freefall's optional `voice` extra (sounddevice).

### Python runtime

- CPython 3.13.18 from python-build-standalone release `20261124`
  (`cpython-3.13.18+20261124-aarch64-apple-darwin-install_only_stripped.tar.gz`,
  SHA-256 `296f0903cccda15a5c9d3d8393cd2204718aeffd9b095a00f812d75c7b1c0967`,
  as pinned by Freefall), <https://github.com/astral-sh/python-build-standalone>.
- License: Python Software Foundation License; the full text, with the
  licenses of the libraries it's built with, is in
  `Contents/Resources/Freefall/python/lib/python3.13/LICENSE.txt`.

## Ollama (detected, never bundled)

Moonlid talks to an Ollama server on this Mac over loopback, either
the one you installed or a private one it starts from your installed
`ollama` binary on port 11435 with its own model folder. Ollama isn't
included or installed by this fork. Models you download are under their own
licenses (for example Qwen3-VL); check them before use.

## BlackHole

- Source: <https://github.com/ExistentialAudio/BlackHole> (Existential Audio)
- License: GNU General Public License v3.0
- Not included, linked or installed. Moonlid only detects a BlackHole
  2ch device you installed yourself (by its Core Audio UID) and plays audio
  to it through Core Audio, as any app can.

## Upstream's packages (unchanged pins from `project.yml`)

| Package | Version | License |
|---|---|---|
| swift-certificates | 1.21.1 | Apache License 2.0 (Apple Inc. and the Swift project authors) |
| swift-asn1 | 1.7.3 | Apache License 2.0 (Apple Inc. and the Swift project authors) |
| swift-crypto | 5.0.3 | Apache License 2.0 (Apple Inc. and the Swift project authors); bundles BoringSSL under its own licenses |

## OpenDive (optional Mac build only)

The standard Mac app and the iOS app don't include OpenDive. The optional Mac
build from `project-opendive.yml` links OpenDive's DiveKit library (MIT),
fetched at revision `30ea89989b41eae3e79d24875b8fce691f993495` from
https://github.com/zicojiao/opendive, which itself adapts code from
open-computer-use (MIT). Their full notices are in
`Integrations/AgentPicker/THIRD_PARTY_NOTICES.md` and must ship with that
build.

## Apple frameworks

Opus encoding and decoding use Apple's built-in codec through
`AVAudioConverter` (`kAudioFormatOpus`). No libopus source or binary is
included. Brightness control calls Apple's private `DisplayServices` and
`CoreBrightness` frameworks at runtime, as Insomnia does. It's enabled only on
macOS majors where it was measured, and fails closed elsewhere.

## Not affiliated

Moonlid isn't made, endorsed or supported by OpenAI, the MeowDisplay or
OpenDisplay projects, the Freefall contributors, the OpenDive contributors,
Google, Ollama, Insomnia's author or Existential Audio. "Skydive" and "ChatGPT" refer
to OpenAI's products, which Moonlid drives only through the Mac's screen,
input and a virtual microphone.

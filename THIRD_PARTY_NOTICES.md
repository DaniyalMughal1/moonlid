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

## Apple frameworks

Opus encoding and decoding use Apple's built-in codec through
`AVAudioConverter` (`kAudioFormatOpus`). No libopus source or binary is
included. Brightness control calls Apple's private `DisplayServices` and
`CoreBrightness` frameworks at runtime, as Insomnia does. It's enabled only on
macOS majors where it was measured, and fails closed elsewhere.

## Not affiliated

Moonlid isn't made, endorsed or supported by OpenAI, the MeowDisplay or
OpenDisplay projects, Insomnia's author or Existential Audio. "Skydive" and "ChatGPT" refer
to OpenAI's products, which Moonlid drives only through the Mac's screen,
input and a virtual microphone.

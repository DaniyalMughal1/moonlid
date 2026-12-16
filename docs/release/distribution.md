# Distributing Moonlid builds

Building from source with `scripts/install.sh` stays the way to get Moonlid:
every user signs their own copy with their own Apple account, and nothing here
changes that. This page covers the binary release path for when the owner
decides to ship one: what the scripts do, what the license requires, and which
steps are blocked until there is a paid Apple Developer Program team.

## Mac disk image

```sh
scripts/release/build-mac-dmg.sh                    # development build
scripts/release/verify-mac-dmg.sh ~/Library/Caches/Moonlid/v02-release/out/Moonlid-0.2.0-UNSIGNED-DEV.dmg
```

`build-mac-dmg.sh` exports the commit at `HEAD` with `git archive` (uncommitted
edits are never in a release), generates the project, deletes derived data and
archives the Mac app in Release with the version from `version.txt` and the
commit count as build number. It then stages a drag-to-Applications disk image:

| In the image | Why |
|---|---|
| `Moonlid.app` and an `Applications` link | the app, installed by dragging |
| `LICENSE.txt` | the GPL-3.0 text (GPL-3.0 §4, §6) |
| `THIRD_PARTY_NOTICES.txt` | upstream credits, the modification notice (§5a), bundled components, non-affiliation |
| `Licenses/` | license and NOTICE files of the Swift packages compiled in (Sparkle: MIT; swift-crypto, swift-certificates, swift-asn1: Apache-2.0, which requires its text and NOTICE files to accompany binaries), with their pinned revisions |
| `SOURCE.txt` | repository URL, full commit hash and how to check it out (§6d) |
| `BUILD-INFO.txt` | version, commit, Xcode and SDK, signing mode, Freefall pin, executable hashes |
| `README-NOT-DISTRIBUTABLE.txt` or `README.txt` | what this image is |

Next to the image it writes `<image>.sha256`, and `Moonlid-<version>-source.tar.gz`
(the same commit as a `git archive`, so the source can be offered from the same
place as the binary) with its own checksum.

Modes:

- **Default / `--dry-run`**: the app keeps Xcode's Apple Development signature
  from the builder's team and the image is unsigned:
  `Moonlid-<version>-UNSIGNED-DEV.dmg`. It runs only on Macs that team owns.
  It is not distributable and its README says so. With `--developer-id NAME`
  added, a dry run also writes the full distribution signing plan (every
  `codesign` command, in order) to the log folder without signing anything.
- **`--developer-id "Developer ID Application: NAME (TEAMID)" --provisioning-profile FILE`**:
  re-signs every Mach-O inside-out with that identity, the hardened runtime
  and a secure timestamp, embeds the Developer ID provisioning profile, signs
  the image and checks it. Output: `Moonlid-<version>-NOT-NOTARIZED.dmg`. The
  script stops with a clear message if the identity isn't in the keychain, the
  profile isn't a Developer ID profile for this App ID and team, or the
  checkout has uncommitted changes.
- **`--notarize --keychain-profile NAME`** (only with the owner's go-ahead):
  submits the signed image with `xcrun notarytool submit --wait`, always
  downloads the notary log, staples the ticket, validates it and asks
  Gatekeeper again. Output: `Moonlid-<version>.dmg`. Nothing is ever sent to
  Apple without this flag, and the script refuses to notarize a commit that
  isn't on a pushed branch (the image's source pointer must resolve).

### What gets signed

The Mac app holds 93 Mach-O files (8 executables), and notarization checks
every one:

| Code | Where | Signed with |
|---|---|---|
| Moonlid | `Contents/MacOS/Moonlid` (arm64 + x86_64) | hardened runtime, the app's entitlements, the embedded profile |
| Recovery helper | `Contents/MacOS/SkydiveRecoveryAgent`, started by `Contents/Library/LaunchAgents/<bundle ID>.recovery.plist` | hardened runtime, identifier `<bundle ID>.recovery`, no entitlements (Xcode's development-only App ID entitlement is dropped: a nonbundled tool can't carry the profile it would need) |
| Sparkle 2.10.1 | `Contents/Frameworks/Sparkle.framework` with `Autoupdate`, `Updater.app`, `Downloader.xpc`, `Installer.xpc` (its four helpers are ad-hoc signed in a development build) | Sparkle's documented order; linked but never started and given no feed. Dropping Sparkle from the Mac target would remove five of these |
| Freefall runtime (optional) | `Contents/Resources/Freefall`: CPython 3.13, its extension modules and dylibs, `freefall-client` (86 Mach-O files: 84 libraries, 2 executables; arm64 only) | libraries first, deepest first; executables with empty entitlements (library validation stays on) |

The app's `keychain-access-groups` entitlement is restricted: macOS honors it
only when a provisioning profile authorizes it, so a Developer ID build needs a
**Developer ID provisioning profile** for the app's App ID (Keychain Sharing
enabled). A development build embeds a development profile instead.

Freefall's code sits in `Contents/Resources`, which Apple's bundle layout
reserves for non-code. Signing each file explicitly, as the script does, is
what notarization needs; if the notary log ever objects to the location, the
fix Apple documents is to move the runtime to `Contents/Frameworks` (or
`Contents/Helpers`) and leave symlinks. Moonlid starts Python with `-I -B` and
`PYTHONDONTWRITEBYTECODE=1`, so it never writes `.pyc` files into the signed
bundle.

### Reproducibility

Same commit, same Xcode, same Freefall bundle: the same source, settings,
version and build number, file timestamps set from the commit time
(`SOURCE_DATE_EPOCH`), `ZERO_AR_DATE=1`, and the builder's home folder mapped
out of C/C++ file names and debug info. What still differs between two builds:
code signatures (signing time or timestamp, and the Info.plist hash they
seal), and the disk image's UUID and dates. The checksum names one specific
image; `BUILD-INFO.txt` records the inputs and the executables' hashes.

Measured: two clean builds on one Mac (build numbers 4 and 11, the same app
source) produced byte-identical `Moonlid` (both architectures, same UUIDs) and
`SkydiveRecoveryAgent` once signatures were removed. To compare two builds:

```sh
cp Moonlid.app/Contents/MacOS/Moonlid /tmp/a && codesign --remove-signature /tmp/a
# same for the other build into /tmp/b, then:
cmp /tmp/a /tmp/b && echo identical
```

### Clean-machine check (before any release)

On a Mac that has never run Moonlid (or a new user account), after the image
is notarized:

1. Download it the way users will (so it's quarantined). Check
   `shasum -a 256 -c Moonlid-<version>.dmg.sha256`.
2. `scripts/release/verify-mac-dmg.sh Moonlid-<version>.dmg --require-distributable`.
3. Open the image, drag Moonlid to Applications, open it: Gatekeeper's first-launch
   dialog must name a notarized app from the team, with no override.
4. Also open it once straight from the image (Gatekeeper translocates it), and
   install over an older Moonlid.
5. Grant Screen Recording, Local Network and, optionally, Accessibility; pair a
   phone; check the recovery helper starts (`launchctl print gui/$(id -u)/<bundle ID>.recovery`).

## iPhone and iPad (TestFlight)

`scripts/release/archive-ios.sh` archives the app and checks it locally. The
steps that need an App Store Connect account, and the licensing question
below, are in [testflight.md](testflight.md).

## Licensing

Moonlid is a modified version of MeowDisplay (GPL-3.0), which builds on
OpenDisplay (GPL-3.0). Giving anyone a binary is "conveying" object code under
GPL-3.0. For the Mac image:

- **License text and notices** (§4, §5): `LICENSE.txt` and
  `THIRD_PARTY_NOTICES.txt` are in the image, byte-identical to the commit
  (the verifier compares them). The modification notice (§5a) is in the notices.
  The app shows a GPL credit and the source link under Settings > About; GPL-3.0 §5(d)
  also expects interactive programs to say there is no warranty and how to view
  the license, which the credit line doesn't yet.
- **Corresponding source** (§6): `SOURCE.txt` points at the public repository and
  the exact commit, and the source archive can be published next to the image.
  The commit must be pushed (and should be tagged, e.g. `v0.2.0`) before the
  image goes to anyone, and must stay available as long as the binary is offered.
  Corresponding Source includes the build scripts (`project.yml`, `generate.sh`,
  `scripts/release/`, `scripts/*freefall*.sh`), which are in the repository.
  The Swift packages are fetched by exact version from their public
  repositories; publishing their source archives alongside is the
  self-contained option.
- **Bundled components**, all compatible with distribution next to GPL-3.0 code:
  Sparkle (MIT), swift-crypto/-certificates/-asn1 and the BoringSSL code in
  swift-crypto (Apache-2.0; texts in `Licenses/`), Insomnia-derived code (MIT,
  text in the notices). Freefall (MIT) and its runtime are separate programs
  Moonlid starts, an aggregate rather than part of the GPL-covered work. Its
  bundle carries Freefall's license, `NOTICE.txt`, CPython's license (PSF, with
  the libraries CPython is built with) and each Python package's own license
  in its `.dist-info`: MIT, BSD, Apache-2.0, PSF, MIT-CMU and MPL-2.0
  (certifi, shipped as source, which is what MPL-2.0 asks for). Pillow's
  license file covers the image libraries it bundles; numpy uses Apple's
  Accelerate and bundles no Fortran runtime; onnxruntime includes its
  `ThirdPartyNotices.txt`. pyobjc-core and five pyobjc framework wheels ship no
  license file of their own; the same MIT text (same authors) is in
  `pyobjc_framework_cocoa`. Adding pyobjc's text to `THIRD_PARTY_NOTICES.md`
  would close that gap.
- **Not bundled**: BlackHole (GPL-3.0; detected by its Core Audio UID only),
  Ollama and any model (detected or started from the user's own install).

### App Store and TestFlight vs GPL-3.0

Facts, for the owner to decide on:

- GPL-3.0 §10 forbids imposing further restrictions on the rights it grants,
  and §12 says that if other obligations make compliance impossible, you may
  not convey the work at all.
- Apps from the App Store (and TestFlight builds) reach users under Apple's
  terms: the standard Licensed Application EULA (a developer may substitute
  its own) and the Usage Rules in the Apple Media Services Terms, which limit
  how and on which devices an app may be used.
- The FSF's position (2010, GNU Go, GPLv2) is that those terms impose
  restrictions the GPL forbids. VLC for iOS was removed from the App Store in
  January 2011 after one of its copyright holders objected; it returned in 2013
  after relicensing. No court has ruled on it.
- Only copyright holders can enforce the GPL. MeowDisplay's author ships
  MeowDisplay on the App Store, which a copyright holder may do with their own
  code; that does not give a fork the same permission for MeowDisplay's or
  OpenDisplay's code. The repository's `LICENSE` is plain GPL-3.0, with no
  App Store exception.
- The App Store installation-information clause (§6, "User Products") applies
  when object code is conveyed with a device, not to app distribution, so it
  isn't the issue here.

Options: keep iOS source-install only (today's path: `scripts/install.sh
--iphone` with a free Personal Team, refreshed every 7 days); obtain a written
additional permission (§7) for App Store/TestFlight distribution from every
copyright holder of the GPL code (MeowDisplay's and OpenDisplay's authors and
contributors) and record it next to `LICENSE`; or distribute anyway with a
custom EULA that defers to GPL-3.0, accepting that a copyright holder can ask
Apple to remove it. Developer ID distribution of the Mac app outside the store
doesn't raise this question.

### Names and trademarks

- Moonlid must not suggest it is made or endorsed by Apple, OpenAI, MeowDisplay,
  OpenDisplay, Freefall, Ollama or Existential Audio; the notices say so and the
  image's README repeats it. Store metadata may name other products only to
  describe compatibility (App Review Guideline 5.2).
- Some internal identifiers still carry upstream or working names
  (`MeowDisplay.xcodeproj`, `OpenSidecar*` targets and the `_opensidecar._tcp`
  Bonjour type, `SkydiveKit`, `SkydiveRecoveryAgent`). Users don't see the
  project and target names, but the helper's file name is visible in Activity
  Monitor and Login Items, and "Sidecar" is an Apple feature name and "Skydive"
  refers to OpenAI's product: keep them out of the app name, icon, store
  listing and marketing.
- Bundle IDs come from each builder's `BUNDLE_ID_PREFIX`. A store or Developer ID
  release needs one permanent, owned reverse-DNS prefix; App Store bundle IDs
  can't be changed after the first upload.

## Blocked steps and what unblocks them

This Mac has one signing identity, an Apple Development certificate from a free
Personal Team.

| Step | Blocked because | Unblocked by |
|---|---|---|
| Developer ID signing of the app and the image | no Developer ID Application certificate; Personal Teams can't create one | Apple Developer Program membership (US$99/year); the Account Holder creates a Developer ID Application certificate |
| Developer ID provisioning profile | needs an explicit App ID with Keychain Sharing under a paid team | membership; register the App ID, create a Developer ID profile, pass it with `--provisioning-profile` |
| Notarization and stapling | only Developer ID-signed code can be notarized; needs notary credentials for the paid team | the two rows above, `xcrun notarytool store-credentials`, and the owner's go-ahead for `--notarize` |
| Gatekeeper acceptance on other Macs, clean-machine check | needs a notarized image, and a second Mac or fresh account | the rows above, then the checklist above |
| iOS App Store export (Apple Distribution certificate, App Store profile) | Personal Team | membership |
| App Store Connect app record, privacy answers, export compliance | no App Store Connect access | membership; the owner creates the record (name availability is only known then) |
| TestFlight internal testing | needs an uploaded, processed build | the rows above and the owner's upload |
| TestFlight external testing, App Store | Beta App Review / App Review, and the GPL question above | the owner's licensing decision, then review |

## References

- Notarizing macOS software before distribution: https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution
- Customizing the notarization workflow: https://developer.apple.com/documentation/security/customizing-the-notarization-workflow
- Resolving common notarization issues: https://developer.apple.com/documentation/security/resolving-common-notarization-issues
- Creating distribution-signed code for macOS: https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac
- Packaging Mac software for distribution: https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution
- Placing content in a bundle: https://developer.apple.com/documentation/bundleresources/placing-content-in-a-bundle
- Embedding nonstandard code structures in a bundle: https://developer.apple.com/documentation/xcode/embedding-nonstandard-code-structures-in-a-bundle
- Hardened Runtime: https://developer.apple.com/documentation/security/hardened-runtime
- TN3125, Inside Code Signing: Provisioning Profiles: https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles
- Sparkle, code signing its helpers: https://sparkle-project.org/documentation/sandboxing/
- GNU GPL v3: https://www.gnu.org/licenses/gpl-3.0.html
- FSF on GNU Go and the App Store (2010): https://www.fsf.org/news/2010-05-app-store-compliance
- Apple Media Services Terms (Usage Rules): https://www.apple.com/legal/internet-services/itunes/
- Licensed Application EULA: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
- App Review Guidelines (5.2 Intellectual Property): https://developer.apple.com/app-store/review/guidelines/

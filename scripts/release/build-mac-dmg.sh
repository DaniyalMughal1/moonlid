#!/bin/bash
# Build Moonlid for the Mac from the committed source and package it as a
# drag-to-Applications disk image with the license, the third-party notices,
# a pointer to the exact corresponding source and a SHA-256 checksum.
#
#   scripts/release/build-mac-dmg.sh [--dry-run]
#       Development build (the default; --dry-run says so explicitly). The app
#       keeps Xcode's Apple Development signature, the disk image is unsigned:
#       Moonlid-<version>-UNSIGNED-DEV.dmg. For testing on Macs you own. NOT for
#       distribution. With --developer-id it also writes the distribution
#       signing plan (every command, in order) without running it.
#
#   scripts/release/build-mac-dmg.sh --developer-id "Developer ID Application: NAME (TEAMID)" \
#       --provisioning-profile Moonlid_Developer_ID.provisionprofile
#       Re-signs every piece of code inside-out with that identity, the hardened
#       runtime and a secure timestamp, embeds the Developer ID provisioning
#       profile (the app's keychain-access-groups entitlement needs one), signs
#       the disk image and verifies it: Moonlid-<version>-NOT-NOTARIZED.dmg.
#
#   Every mode also writes <image>.sha256 and Moonlid-<version>-source.tar.gz
#   (git archive of the same commit, to offer next to the image) with its checksum.
#
#   ... --notarize --keychain-profile NAME
#       Only with the owner's go-ahead: submits the signed disk image to Apple's
#       notary service (xcrun notarytool, credentials from that keychain
#       profile), waits, saves the log, staples the ticket and checks Gatekeeper
#       again: Moonlid-<version>.dmg. Nothing is ever submitted without
#       --notarize.
#
# Other options:
#   --version X.Y.Z        instead of version.txt
#   --build-number N       instead of the commit count
#   --no-freefall          leave the optional Freefall runtime out
#   --out DIR              where the disk image goes (default: $ROOT/out)
#   --log-dir DIR          build logs and records (default: $ROOT/logs)
#   --no-background        don't run xcodebuild at background priority
#   --reuse-archive        development images only: repackage the last archive
#                          (and the commit it was built from) without rebuilding
#
# ROOT is ~/Library/Caches/Moonlid/v02-release (MOONLID_RELEASE_ROOT overrides).
# The build always uses the commit at HEAD, exported with `git archive`, so the
# source pointer in the disk image names exactly what was built; uncommitted
# edits are not included. Derived data is deleted and rebuilt every run.
#
# It never uses sudo, never installs anything, never uploads unless --notarize
# is given, and never prints the team ID.
set -euo pipefail

. "$(cd "$(dirname "$0")" && pwd -P)/lib.sh"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

DRY_RUN=0 IDENTITY="" PROFILE="" NOTARIZE=0 KEYCHAIN_PROFILE="" VERSION_OVERRIDE="" BUILD_OVERRIDE=""
WITH_FREEFALL=1 OUT_DIR="" LOG_DIR="" REUSE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --developer-id) shift; IDENTITY="${1:-}"; [ -n "$IDENTITY" ] || die "--developer-id needs the identity's full name" ;;
    --provisioning-profile) shift; PROFILE="${1:-}" ;;
    --notarize) NOTARIZE=1 ;;
    --keychain-profile) shift; KEYCHAIN_PROFILE="${1:-}" ;;
    --version) shift; VERSION_OVERRIDE="${1:-}" ;;
    --build-number) shift; BUILD_OVERRIDE="${1:-}" ;;
    --no-freefall) WITH_FREEFALL=0 ;;
    --out) shift; OUT_DIR="${1:-}" ;;
    --log-dir) shift; LOG_DIR="${1:-}" ;;
    --no-background) RELEASE_BACKGROUND=0 ;;
    --reuse-archive) REUSE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

# ---------- what was asked ----------
if [ -n "$IDENTITY" ]; then
  case "$IDENTITY" in "Developer ID Application: "*) ;; *) die "--developer-id must name a \"Developer ID Application: ...\" identity (Apple Development, Apple Distribution and ad-hoc signatures can't be notarized)" ;; esac
fi
if [ "$NOTARIZE" = 1 ]; then
  [ -n "$IDENTITY" ] || die "--notarize needs --developer-id: only Developer ID-signed code can be notarized"
  [ -n "$KEYCHAIN_PROFILE" ] || die "--notarize needs --keychain-profile NAME (made once with: xcrun notarytool store-credentials NAME)"
  [ "$DRY_RUN" = 0 ] || die "--notarize and --dry-run together: a dry run never submits anything. Drop one."
fi
[ -z "$KEYCHAIN_PROFILE" ] || [ "$NOTARIZE" = 1 ] || die "--keychain-profile is only used with --notarize, which submits to Apple. Pass --notarize too if that's what you want."
if [ -n "$IDENTITY" ] && [ "$DRY_RUN" = 0 ]; then MODE=developer-id; else MODE=development; fi
PLAN_ONLY=0; if [ -n "$IDENTITY" ] && [ "$DRY_RUN" = 1 ]; then PLAN_ONLY=1; fi
[ "$REUSE" = 0 ] || [ "$MODE" = development ] || die "--reuse-archive is for development images; a Developer ID build always archives from scratch"

ROOT="${MOONLID_RELEASE_ROOT:-$HOME/Library/Caches/Moonlid/v02-release}"
OUT_DIR="${OUT_DIR:-$ROOT/out}"
LOG_DIR="${LOG_DIR:-$ROOT/logs}"
SRC="$ROOT/src-mac"
DD="$ROOT/DD"
PKGS="$ROOT/SourcePackages"
WORK="$ROOT/mac"
ARCHIVE="$WORK/Moonlid.xcarchive"
STAGE="$WORK/stage"
mkdir -p "$ROOT" "$OUT_DIR" "$LOG_DIR" "$WORK"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"; LOG_DIR="$(cd "$LOG_DIR" && pwd -P)"

# ---------- preflight ----------
step "Preflight"
[ "$(uname -s)" = Darwin ] || die "macOS only"
for t in git xcodebuild xcodegen hdiutil codesign ditto shasum plutil; do need_tool "$t" "Install Xcode (and XcodeGen: brew install xcodegen)."; done
REPO="$(release_repo)"
load_env "$REPO"
REV=HEAD
if [ "$REUSE" = 1 ]; then
  [ -f "$WORK/archive.commit" ] && [ -d "$ARCHIVE" ] && [ -d "$SRC" ] || die "--reuse-archive: no previous archive here; run once without it"
  REV="$(cat "$WORK/archive.commit")"
fi
repo_facts "$REPO" "$REV"
resolve_version "$REPO" "$VERSION_OVERRIDE" "$REV"
resolve_build_number "$REPO" "$BUILD_OVERRIDE" "$REV"
xcode_facts
case "$HOME" in *' '*) die "the home folder path has a space; the path-scrubbing compiler flags can't express it" ;; esac
ok "Moonlid $MARKETING_VERSION ($BUILD_NUMBER) from $COMMIT_SHORT${TAG:+ ($TAG)}, Xcode $XCODE_VERSION ($XCODE_BUILD), team $(mask "$DEVELOPMENT_TEAM")"
[ "$DIRTY" = 0 ] || warn "the checkout has uncommitted changes; they are NOT in this build (it uses commit $COMMIT_SHORT)."
[ "$REUSE" = 0 ] || warn "reusing the archive of $COMMIT_SHORT; packaging from the current scripts"
if [ "$PUBLISHED" = 0 ]; then
  [ "$NOTARIZE" = 0 ] || die "commit $COMMIT_SHORT isn't on any pushed branch (no origin/* branch contains it). GPL-3.0 needs the corresponding source available where SOURCE.txt points: push it first."
  warn "commit $COMMIT_SHORT isn't on any pushed branch yet; SOURCE.txt points to it, so push it before anyone else gets this image."
fi
[ "$MODE" = development ] || [ "$DIRTY" = 0 ] || die "a Developer ID build must come from a clean checkout. Commit or stash first."
FREE="$(free_gb "$ROOT")"
[ "$FREE" -ge 6 ] || die "only ${FREE} GB free; a release build needs about 6 GB"
ok "${FREE} GB free"

FREEFALL_SRC="${SKYDIVE_FREEFALL_BUNDLE:-$HOME/Library/Caches/SkydiveRemote/freefall-bundle}"
if [ "$WITH_FREEFALL" = 1 ] && [ -x "$FREEFALL_SRC/Freefall/python/bin/python3" ] && [ -x "$FREEFALL_SRC/Freefall/freefall-client" ]; then
  FREEFALL=included; ok "Freefall runtime: $(printf '%s' "$FREEFALL_SRC" | scrub_home)"
else
  FREEFALL=omitted; FREEFALL_SRC="$ROOT/no-freefall"
  note "Freefall runtime: left out (it's optional; Moonlid shows Freefall as unavailable)"
fi

if [ -n "$IDENTITY" ]; then
  if signing_identities | grep -Fxq "$IDENTITY"; then
    ok "signing identity present: Developer ID Application"
    IDENTITY_TEAM="$(printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]\{10\}\))$/\1/p')"
    [ -z "$IDENTITY_TEAM" ] || [ "$IDENTITY_TEAM" = "$DEVELOPMENT_TEAM" ] || die "the identity's team ($(mask "$IDENTITY_TEAM")) isn't DEVELOPMENT_TEAM in .env ($(mask "$DEVELOPMENT_TEAM")); the bundle IDs and provisioning profile must belong to the signing team"
  elif [ "$PLAN_ONLY" = 1 ]; then
    note "signing identity NOT in the keychain; writing the plan anyway (dry run)"
  else
    printf '\nThe keychain has these code-signing identities:\n' >&2
    signing_identities | sed -E 's/^([^:]+): .*\(([A-Z0-9]{8})([A-Z0-9]{2})\)$/  \1 (******\3)/' >&2
    die "\"$(printf '%s' "$IDENTITY" | sed -E 's/\(([A-Z0-9]{8})([A-Z0-9]{2})\)/(******\2)/')\" isn't in the keychain. A Developer ID Application certificate needs a paid Apple Developer Program membership (Account Holder creates it: Xcode > Settings > Accounts > Manage Certificates)."
  fi
  if [ "$PLAN_ONLY" = 0 ]; then
    [ -n "$PROFILE" ] || die "--developer-id needs --provisioning-profile FILE: Moonlid claims keychain-access-groups, a restricted entitlement that only a Developer ID provisioning profile authorizes (developer.apple.com > Profiles > Developer ID, for the app's bundle ID)"
    [ -f "$PROFILE" ] || die "no provisioning profile at $PROFILE"
  fi
  if [ "$NOTARIZE" = 1 ]; then
    need_tool xcrun "Install Xcode."
    xcrun notarytool history --keychain-profile "$KEYCHAIN_PROFILE" >/dev/null 2>&1 \
      || die "notarytool can't use keychain profile '$KEYCHAIN_PROFILE'. Create it once: xcrun notarytool store-credentials $KEYCHAIN_PROFILE --apple-id ... --team-id ... (app-specific password)"
    ok "notary credentials: keychain profile '$KEYCHAIN_PROFILE'"
  fi
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$LOG_DIR/mac-$MARKETING_VERSION-$BUILD_NUMBER-$TS"
mkdir -p "$LOG"
export SOURCE_DATE_EPOCH="$COMMIT_EPOCH" ZERO_AR_DATE=1

# ---------- build ----------
if [ "$REUSE" = 0 ]; then
step "Exporting commit $COMMIT_SHORT and generating the project"
export_source "$REPO" "$SRC" "$LOG/generate.log"
ok "$(printf '%s' "$SRC" | scrub_home)"

step "Archiving the Mac app (Release, clean derived data; several minutes)"
rm -rf "$DD" "$ARCHIVE" "$WORK/archive.commit"
mkdir -p "$PKGS"
PREFIX_MAPS=()
while IFS= read -r s; do PREFIX_MAPS+=("$s"); done < <(prefix_map_settings)
set +e
( cd "$SRC" && SKYDIVE_FREEFALL_BUNDLE="$FREEFALL_SRC" bg xcodebuild archive \
    -project MeowDisplay.xcodeproj -scheme OpenSidecarMac -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" \
    -derivedDataPath "$DD" -clonedSourcePackagesDirPath "$PKGS" -allowProvisioningUpdates \
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" MARKETING_VERSION="$MARKETING_VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    "${PREFIX_MAPS[@]}" ) > "$LOG/xcodebuild-archive.log" 2>&1
STATUS=$?
set -e
mask_log "$LOG/xcodebuild-archive.log"
if [ "$STATUS" != 0 ]; then
  grep -E 'error:|requires a development team|No Account|provisioning' "$LOG/xcodebuild-archive.log" | head -15 | scrub_home >&2
  die "the archive failed (log: $LOG/xcodebuild-archive.log)"
fi
printf '%s\n' "$COMMIT" > "$WORK/archive.commit"
fi
APP="$ARCHIVE/Products/Applications/Moonlid.app"
[ -d "$APP" ] || die "the archive has no Products/Applications/Moonlid.app"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
GOT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
GOT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
[ "$GOT_VERSION" = "$MARKETING_VERSION" ] && [ "$GOT_BUILD" = "$BUILD_NUMBER" ] || die "the app says $GOT_VERSION ($GOT_BUILD), expected $MARKETING_VERSION ($BUILD_NUMBER)"
if [ "$REUSE" = 1 ]; then
  if [ -d "$APP/Contents/Resources/Freefall" ]; then FREEFALL=included; else FREEFALL=omitted; fi
elif [ "$FREEFALL" = included ]; then [ -x "$APP/Contents/Resources/Freefall/python/bin/python3" ] || die "Freefall was available but isn't in the app"; fi
codesign --verify --deep --strict "$APP" || die "the archived app's signature doesn't verify"
ok "$BUNDLE_ID $GOT_VERSION ($GOT_BUILD), Freefall $FREEFALL"

# ---------- staging ----------
step "Staging the disk image contents"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Moonlid.app"
ln -s /Applications "$STAGE/Applications"
git -C "$REPO" show "$COMMIT:THIRD_PARTY_NOTICES.md" > "$STAGE/THIRD_PARTY_NOTICES.txt"
git -C "$REPO" show "$COMMIT:LICENSE" > "$STAGE/LICENSE.txt"

# The Swift packages compiled into the app, at the revisions this build resolved,
# with their license and NOTICE files (Apache-2.0 4(a)/(d), MIT's notice clause).
RESOLVED="$SRC/MeowDisplay.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
[ -f "$RESOLVED" ] || die "no Package.resolved in the generated project"
mkdir -p "$STAGE/Licenses"
{
  printf 'Swift packages compiled into Moonlid.app %s (build %s), as resolved for this build.\n' "$MARKETING_VERSION" "$BUILD_NUMBER"
  printf 'Each folder here holds that package'"'"'s license and NOTICE files, unmodified.\n\n'
} > "$STAGE/Licenses/PACKAGES.txt"
NPINS="$(plutil -extract pins raw -o - "$RESOLVED")"
i=0
while [ "$i" -lt "$NPINS" ]; do
  loc="$(plutil -extract "pins.$i.location" raw -o - "$RESOLVED")"
  pver="$(plutil -extract "pins.$i.state.version" raw -o - "$RESOLVED" 2>/dev/null || echo '-')"
  prev="$(plutil -extract "pins.$i.state.revision" raw -o - "$RESOLVED")"
  name="$(basename "${loc%.git}")"
  printf '%-20s %-8s %s  %s\n' "$name" "$pver" "$prev" "$loc" >> "$STAGE/Licenses/PACKAGES.txt"
  [ -d "$PKGS/checkouts/$name" ] || die "no checkout for package $name"
  mkdir -p "$STAGE/Licenses/$name"
  found=0
  for f in "$PKGS/checkouts/$name"/LICENSE* "$PKGS/checkouts/$name"/NOTICE* "$PKGS/checkouts/$name"/COPYING*; do
    [ -f "$f" ] || continue
    cp "$f" "$STAGE/Licenses/$name/"; found=1
  done
  [ "$found" = 1 ] || die "package $name has no LICENSE/NOTICE/COPYING file to ship"
  i=$((i + 1))
done

FREEFALL_PIN=""
if [ "$FREEFALL" = included ] && [ -f "$APP/Contents/Resources/Freefall/SKYDIVE_BUNDLE.json" ]; then
  FREEFALL_PIN="$(sed -n 's/.*"freefall_commit": *"\([0-9a-f]\{40\}\)".*/\1/p' "$APP/Contents/Resources/Freefall/SKYDIVE_BUNDLE.json")"
fi

{
  printf 'Moonlid %s (build %s): where to get the exact source of this build\n\n' "$MARKETING_VERSION" "$BUILD_NUMBER"
  printf 'Moonlid is free software under the GNU General Public License v3.0\n'
  printf '(LICENSE.txt). This disk image contains object code built from:\n\n'
  printf '  Repository: %s\n' "$SOURCE_URL"
  printf '  Commit:     %s\n' "$COMMIT"
  [ -z "$TAG" ] || printf '  Tag:        %s\n' "$TAG"
  printf '\nTo get it:\n\n'
  printf '  git clone %s.git moonlid\n' "$SOURCE_URL"
  printf '  cd moonlid && git checkout %s\n\n' "$COMMIT"
  printf 'The scripts that built this image are in that commit:\n'
  printf '  scripts/release/build-mac-dmg.sh (this disk image), project.yml and\n'
  printf '  generate.sh (the Xcode project), scripts/bundle-freefall.sh and\n'
  printf '  scripts/embed-freefall.sh (the optional Freefall runtime).\n'
  printf '\nThe Swift packages it was compiled with, at exact revisions, are listed in\n'
  printf 'Licenses/PACKAGES.txt (they are fetched from those public repositories).\n'
  if [ -n "$FREEFALL_PIN" ]; then
    printf '\nThe bundled Freefall runtime (MIT; not part of the GPL-covered work) was\n'
    printf 'built from https://github.com/walidboulanouar/freefall at commit\n'
    printf '%s with its own packager. Every Python package in it and its\n' "$FREEFALL_PIN"
    printf 'SHA-256 is listed in Moonlid.app/Contents/Resources/Freefall/manifest.json.\n'
  fi
  printf '\nIf the link above stops working, ask the distributor of this image for the\n'
  printf 'source (GPL-3.0 section 6).\n'
} > "$STAGE/SOURCE.txt"

DEV_ID_NAME="Moonlid-$MARKETING_VERSION"
if [ "$MODE" = development ]; then
  DMG_NAME="Moonlid-$MARKETING_VERSION-UNSIGNED-DEV.dmg"
  cat > "$STAGE/README-NOT-DISTRIBUTABLE.txt" <<EOF
THIS DISK IMAGE IS NOT FOR DISTRIBUTION.

Moonlid $MARKETING_VERSION (build $BUILD_NUMBER), development build of commit $COMMIT_SHORT.

- The app is signed with an Apple Development certificate (the builder's own
  team), for running on Macs that team owns. It is not signed with a Developer ID,
  not notarized, and the disk image itself is unsigned.
- On any other Mac, Gatekeeper blocks it ("Apple could not verify..."). Don't
  work around that for someone else; give them the source instead
  (scripts/install.sh builds and signs it with their own Apple account).
- A distributable build needs a Developer ID Application certificate and
  notarization: see docs/release/distribution.md in the source.

Install on your own Mac: drag Moonlid.app onto Applications. The source install
(scripts/install.sh) stays the supported way to get Moonlid.
EOF
else
  if [ "$NOTARIZE" = 1 ]; then DMG_NAME="$DEV_ID_NAME.dmg"; else DMG_NAME="$DEV_ID_NAME-NOT-NOTARIZED.dmg"; fi
  cat > "$STAGE/README.txt" <<EOF
Moonlid $MARKETING_VERSION (build $BUILD_NUMBER)

Drag Moonlid.app onto Applications, then open it from Applications.

Moonlid is free software under the GNU General Public License v3.0
(LICENSE.txt). SOURCE.txt says where to get the exact source of this build.
THIRD_PARTY_NOTICES.txt lists the work it's based on (MeowDisplay, OpenDisplay)
and the components it carries. Moonlid isn't made or endorsed by Apple, OpenAI,
or the MeowDisplay or OpenDisplay projects.
EOF
fi

{
  printf 'Moonlid %s (build %s)\n' "$MARKETING_VERSION" "$BUILD_NUMBER"
  printf 'commit=%s\n' "$COMMIT"
  printf 'tag=%s\n' "${TAG:-none}"
  printf 'source=%s\n' "$SOURCE_URL"
  printf 'source_date_epoch=%s\n' "$COMMIT_EPOCH"
  printf 'signing=%s\n' "$( [ "$MODE" = development ] && echo 'Apple Development (development only, not distributable)' || echo 'Developer ID Application' )"
  printf 'notarized=%s\n' "$( [ "$NOTARIZE" = 1 ] && echo 'yes (stapled)' || echo no )"
  printf 'xcode=%s (%s)\n' "$XCODE_VERSION" "$XCODE_BUILD"
  printf 'sdk=%s\n' "$(/usr/libexec/PlistBuddy -c 'Print :DTSDKName' "$APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
  printf 'minimum_macos=%s\n' "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
  printf 'architectures=%s\n' "$(lipo -archs "$APP/Contents/MacOS/Moonlid" 2>/dev/null || echo unknown)"
  printf 'freefall=%s%s\n' "$FREEFALL" "${FREEFALL_PIN:+ (freefall commit $FREEFALL_PIN, arm64 only)}"
  printf 'sha256 Contents/MacOS/Moonlid=%s\n' "$(shasum -a 256 "$APP/Contents/MacOS/Moonlid" | awk '{print $1}')"
  printf 'sha256 Contents/MacOS/SkydiveRecoveryAgent=%s\n' "$(shasum -a 256 "$APP/Contents/MacOS/SkydiveRecoveryAgent" | awk '{print $1}')"
} > "$STAGE/BUILD-INFO.txt"
ok "Moonlid.app, Applications link, LICENSE.txt, THIRD_PARTY_NOTICES.txt, Licenses/ ($NPINS packages), SOURCE.txt, BUILD-INFO.txt, $( [ "$MODE" = development ] && echo README-NOT-DISTRIBUTABLE.txt || echo README.txt )"

# ---------- Developer ID signing (inside-out) ----------
# Follows Apple's "Creating distribution-signed code for macOS": every Mach-O
# signed explicitly, nested code before what contains it, --timestamp, the
# hardened runtime, entitlements only on main executables, no --deep. Sparkle's
# pieces follow Sparkle's own instructions. Anything not in the plan fails.
PLAN="$LOG/distribution-signing-plan.txt"
run_sign() {
  if [ "$MODE" = developer-id ]; then "$@"; return; fi
  local a out=""
  for a in "$@"; do
    [ "$a" != "$IDENTITY" ] || a="<Developer ID Application identity>"
    a="${a#"$STAGE"/}"
    case "$a" in *[!A-Za-z0-9_./:=+,@-]*) a="'$a'" ;; esac
    out="$out $a"
  done
  printf '%s\n' "${out# }" | scrub_home >> "$PLAN"
}

sign_for_distribution() {
  # Entitlements carry the team ID: they stay in the cache, not with the logs.
  local app="$1" ents="$WORK/entitlements" f rel kind ver sparkle
  rm -rf "$ents"; mkdir -p "$ents"
  : > "$PLAN"
  printf '# Distribution signing plan for %s %s (%s), commit %s\n# Identity: Developer ID Application (name withheld)\n\n' "$BUNDLE_ID" "$MARKETING_VERSION" "$BUILD_NUMBER" "$COMMIT_SHORT" >> "$PLAN"
  local cs=(/usr/bin/codesign --force --timestamp --sign "$IDENTITY")

  # Every Mach-O file in the app, classified by where it lives.
  local inv="$LOG/macho-inventory.txt"
  : > "$inv"
  find "$app" -type f -print0 | while IFS= read -r -d '' f; do
    case "$(/usr/bin/file -b "$f")" in
      *Mach-O*executable*) printf 'exe\t%s\n' "$f" ;;
      *Mach-O*) printf 'lib\t%s\n' "$f" ;;
    esac
  done > "$inv"
  while IFS=$'\t' read -r kind f; do
    rel="${f#"$app"/}"
    case "$rel" in
      Contents/MacOS/Moonlid|Contents/MacOS/SkydiveRecoveryAgent) ;;
      Contents/Frameworks/Sparkle.framework/*) ;;
      Contents/Resources/Freefall/*) ;;
      *) die "unexpected code in the app: $rel. Add it to the signing plan in $0 before distributing." ;;
    esac
  done < "$inv"
  printf '# %s Mach-O files: %s executables, %s libraries\n\n' "$(wc -l < "$inv" | tr -d ' ')" "$(grep -c '^exe' "$inv" || true)" "$(grep -c '^lib' "$inv" || true)" >> "$PLAN"

  # 1. Freefall: libraries deepest first, then executables (empty entitlements:
  #    with a team identity, library validation stays on).
  if [ -d "$app/Contents/Resources/Freefall" ]; then
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict/></plist>\n' > "$ents/freefall.entitlements"
    plutil -lint -s "$ents/freefall.entitlements"
    printf '# Freefall runtime (Contents/Resources/Freefall)\n' >> "$PLAN"
    grep "^lib" "$inv" | cut -f2- | grep "/Contents/Resources/Freefall/" \
      | awk -F/ '{ print NF "\t" $0 }' | sort -rn -k1,1 | cut -f2- \
      | while IFS= read -r f; do run_sign "${cs[@]}" --options runtime "$f"; done
    grep "^exe" "$inv" | cut -f2- | grep "/Contents/Resources/Freefall/" \
      | awk -F/ '{ print NF "\t" $0 }' | sort -rn -k1,1 | cut -f2- \
      | while IFS= read -r f; do
          run_sign "${cs[@]}" --options runtime --entitlements "$ents/freefall.entitlements" -i "$BUNDLE_ID.freefall.$(basename "$f")" "$f"
        done
  fi

  # 2. Sparkle (linked, never started in Moonlid), per Sparkle's documentation.
  sparkle="$app/Contents/Frameworks/Sparkle.framework"
  if [ -d "$sparkle" ]; then
    ver="$(readlink "$sparkle/Versions/Current")"
    printf '\n# Sparkle.framework (Versions/%s)\n' "$ver" >> "$PLAN"
    for f in "XPCServices/Installer.xpc" "XPCServices/Downloader.xpc" "Autoupdate" "Updater.app"; do
      [ -e "$sparkle/Versions/$ver/$f" ] || continue
      if [ "$f" = XPCServices/Downloader.xpc ]; then
        run_sign "${cs[@]}" --options runtime --preserve-metadata=entitlements "$sparkle/Versions/$ver/$f"
      else
        run_sign "${cs[@]}" --options runtime "$sparkle/Versions/$ver/$f"
      fi
    done
    run_sign "${cs[@]}" --options runtime "$sparkle"
  fi

  # 3. The recovery helper (a nonbundled tool, launched by its LaunchAgent plist):
  #    an identifier shaped like a bundle ID, no development-only entitlements.
  local helper="$app/Contents/MacOS/SkydiveRecoveryAgent" helper_id
  if [ -f "$helper" ]; then
    # Apple: nonbundled code gets an identifier shaped like a bundle ID.
    helper_id="$BUNDLE_ID.recovery"
    codesign -d --entitlements - --xml "$helper" > "$ents/helper.entitlements" 2>/dev/null || true
    printf '\n# Recovery helper\n' >> "$PLAN"
    if [ -s "$ents/helper.entitlements" ]; then
      plutil -convert xml1 "$ents/helper.entitlements"
      # Xcode adds the App ID and team (and, for debugging, get-task-allow) to
      # every development signature. The helper doesn't use the keychain, and
      # a nonbundled tool can't carry the profile those would need, so they go.
      for k in com.apple.security.get-task-allow com.apple.application-identifier com.apple.developer.team-identifier; do
        /usr/libexec/PlistBuddy -c "Delete :$k" "$ents/helper.entitlements" >/dev/null 2>&1 || true
      done
      if plutil -p "$ents/helper.entitlements" | grep -Eq 'keychain-access-groups|com\.apple\.developer\.'; then
        die "the recovery helper claims a restricted entitlement; a nonbundled tool can't carry a provisioning profile"
      fi
    fi
    if [ -s "$ents/helper.entitlements" ] && [ -n "$(plutil -p "$ents/helper.entitlements" | sed -n '/=>/p')" ]; then
      run_sign "${cs[@]}" --options runtime --entitlements "$ents/helper.entitlements" -i "$helper_id" "$helper"
    else
      run_sign "${cs[@]}" --options runtime -i "$helper_id" "$helper"
    fi
  fi

  # 4. The app: Developer ID provisioning profile, then its entitlements (from
  #    the development signature, minus get-task-allow), hardened runtime.
  codesign -d --entitlements - --xml "$app" > "$ents/app.entitlements" 2>/dev/null
  plutil -convert xml1 "$ents/app.entitlements"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$ents/app.entitlements" >/dev/null 2>&1 || true
  plutil -lint -s "$ents/app.entitlements"
  printf '\n# The app (entitlements: %s)\n' "$(plutil -p "$ents/app.entitlements" | sed -n 's/^  "\([^"]*\)" => .*/\1/p' | tr '\n' ' ')" >> "$PLAN"
  if [ "$PLAN_ONLY" = 0 ]; then check_profile "$PROFILE"; fi
  run_sign /bin/cp "${PROFILE:-<Developer ID provisioning profile>}" "$app/Contents/embedded.provisionprofile"
  run_sign "${cs[@]}" --options runtime --entitlements "$ents/app.entitlements" "$app"
}

# A Developer ID provisioning profile for this app, from this team, not expired.
check_profile() {
  local p="$1" pl="$LOG/profile.plist" team appid exp
  security cms -D -i "$p" > "$pl" 2>/dev/null || die "$p isn't a provisioning profile"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$pl" 2>/dev/null)" = true ] \
    || die "$p isn't a Developer ID profile (Developer ID profiles provision all devices; this one lists devices: a development profile)"
  team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$pl" 2>/dev/null || true)"
  [ "$team" = "$DEVELOPMENT_TEAM" ] || die "the profile belongs to team $(mask "$team"), not $(mask "$DEVELOPMENT_TEAM")"
  appid="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$pl" 2>/dev/null || true)"
  [ "$appid" = "$team.$BUNDLE_ID" ] || die "the profile is for App ID ${appid#*.}, not $BUNDLE_ID"
  exp="$(/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' "$pl" 2>/dev/null || true)"
  [ "$(date -j -f '%a %b %d %T %Z %Y' "$exp" +%s 2>/dev/null || echo 0)" -gt "$(date +%s)" ] || die "the profile expired ($exp)"
  /usr/libexec/PlistBuddy -c 'Print :Entitlements:keychain-access-groups' "$pl" >/dev/null 2>&1 \
    || die "the profile doesn't authorize keychain-access-groups (enable Keychain Sharing for the App ID, then regenerate it)"
  ok "provisioning profile: Developer ID, App ID $BUNDLE_ID, expires $exp"
}

if [ -n "$IDENTITY" ]; then
  if [ "$PLAN_ONLY" = 1 ]; then
    step "Developer ID signing plan (dry run: nothing is signed)"
    sign_for_distribution "$STAGE/Moonlid.app"
    ok "$(grep -c '^/usr/bin/codesign' "$PLAN") codesign commands written to $PLAN"
  else
    step "Signing for Developer ID distribution (inside-out, hardened runtime, secure timestamp)"
    sign_for_distribution "$STAGE/Moonlid.app"
    codesign --verify --deep --strict --verbose=2 "$STAGE/Moonlid.app" > "$LOG/codesign-verify.txt" 2>&1 || { cat "$LOG/codesign-verify.txt" >&2; die "the re-signed app doesn't verify"; }
    codesign -d -vv "$STAGE/Moonlid.app" 2>&1 | grep -q '^Authority=Developer ID Application' || die "the app isn't signed by a Developer ID Application certificate"
    codesign -d -vv "$STAGE/Moonlid.app" 2>&1 | grep -q '^Timestamp=' || die "the app's signature has no secure timestamp"
    if codesign -d --entitlements - --xml "$STAGE/Moonlid.app" 2>/dev/null | grep -q 'get-task-allow'; then die "get-task-allow is still claimed"; fi
    ok "codesign --verify --deep --strict passes"
    spctl --assess --type execute -vv "$STAGE/Moonlid.app" > "$LOG/spctl-app-before-notarization.txt" 2>&1 || true
    note "Gatekeeper before notarization: $(head -2 "$LOG/spctl-app-before-notarization.txt" | tr '\n' ' ' | sed "s#$STAGE/##")"
  fi
fi

# ---------- disk image ----------
step "Creating $DMG_NAME"
# Same timestamps for everything we put in, so two builds of a commit differ only
# where the tools add their own (code signatures, the image's UUID and dates).
find "$STAGE" -exec touch -h -t "$(date -u -r "$COMMIT_EPOCH" +%Y%m%d%H%M.%S)" {} + 2>/dev/null || true
DMG="$OUT_DIR/$DMG_NAME"
rm -f "$DMG" "$DMG.sha256"
bg hdiutil create -volname "Moonlid $MARKETING_VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" > "$LOG/hdiutil-create.log" 2>&1 \
  || { cat "$LOG/hdiutil-create.log" >&2; die "hdiutil create failed"; }
hdiutil verify "$DMG" > "$LOG/hdiutil-verify.log" 2>&1 || { cat "$LOG/hdiutil-verify.log" >&2; die "hdiutil verify failed"; }
ok "$(du -h "$DMG" | cut -f1) $DMG"

if [ "$MODE" = developer-id ]; then
  codesign --force --timestamp --sign "$IDENTITY" -i "$BUNDLE_ID.dmg" "$DMG"
  codesign --verify --strict --verbose=2 "$DMG" > "$LOG/codesign-verify-dmg.txt" 2>&1 || { cat "$LOG/codesign-verify-dmg.txt" >&2; die "the disk image's signature doesn't verify"; }
  ok "disk image signed (Developer ID, timestamped)"
fi

# ---------- notarization (only with --notarize) ----------
if [ "$NOTARIZE" = 1 ]; then
  step "Notarizing (submitting $DMG_NAME to Apple's notary service and waiting)"
  set +e
  xcrun notarytool submit "$DMG" --keychain-profile "$KEYCHAIN_PROFILE" --wait --output-format json > "$LOG/notarytool-submit.json" 2> "$LOG/notarytool-submit.err"
  STATUS=$?
  set -e
  SUBMISSION="$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' "$LOG/notarytool-submit.json" | head -1)"
  RESULT="$(sed -n 's/.*"status" *: *"\([^"]*\)".*/\1/p' "$LOG/notarytool-submit.json" | head -1)"
  if [ -n "$SUBMISSION" ]; then
    xcrun notarytool log "$SUBMISSION" --keychain-profile "$KEYCHAIN_PROFILE" "$LOG/notary-log.json" > /dev/null 2>&1 || warn "couldn't download the notary log"
  fi
  [ "$STATUS" = 0 ] && [ "$RESULT" = Accepted ] || die "notarization result: ${RESULT:-none} (submission ${SUBMISSION:-?}). The log: $LOG/notary-log.json"
  ok "Accepted (submission $SUBMISSION). Log: $LOG/notary-log.json"
  xcrun stapler staple "$DMG" > "$LOG/stapler-staple.log" 2>&1 || { cat "$LOG/stapler-staple.log" >&2; die "stapling failed"; }
  xcrun stapler validate "$DMG" > "$LOG/stapler-validate.log" 2>&1 || { cat "$LOG/stapler-validate.log" >&2; die "the stapled ticket doesn't validate"; }
  spctl --assess --type open --context context:primary-signature -vv "$DMG" > "$LOG/spctl-dmg.txt" 2>&1 || { cat "$LOG/spctl-dmg.txt" >&2; die "Gatekeeper rejects the notarized disk image"; }
  ok "ticket stapled; Gatekeeper accepts the disk image: $(head -2 "$LOG/spctl-dmg.txt" | tail -1)"
fi

# ---------- checksum, and the source to offer next to the image ----------
( cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256" )
ok "SHA-256 $(cut -d' ' -f1 "$DMG.sha256")"
SRC_TGZ="Moonlid-$MARKETING_VERSION-source.tar.gz"
git -C "$REPO" archive --format=tar.gz --prefix="moonlid-$MARKETING_VERSION/" -o "$OUT_DIR/$SRC_TGZ" "$COMMIT"
( cd "$OUT_DIR" && shasum -a 256 "$SRC_TGZ" > "$SRC_TGZ.sha256" )
ok "source archive: $SRC_TGZ ($(du -h "$OUT_DIR/$SRC_TGZ" | cut -f1), commit $COMMIT_SHORT)"

{
  cat "$STAGE/BUILD-INFO.txt"
  printf 'dmg=%s\n' "$DMG_NAME"
  printf 'dmg_bytes=%s\n' "$(stat -f %z "$DMG")"
  printf 'dmg_sha256=%s\n' "$(cut -d' ' -f1 "$DMG.sha256")"
  printf 'source_archive=%s sha256=%s\n' "$SRC_TGZ" "$(cut -d' ' -f1 "$OUT_DIR/$SRC_TGZ.sha256")"
  printf 'built_at=%s\n' "$TS"
} > "$LOG/build-record.txt"
for f in "$LOG"/codesign-verify*.txt "$LOG"/spctl-*.txt "$LOG"/stapler-*.log "$LOG"/notarytool-*; do mask_log "$f"; done

step "Done"
note "Disk image: $DMG"
note "Checksum:   $DMG.sha256"
note "Source:     $OUT_DIR/$SRC_TGZ"
note "Logs:       $LOG"
note "Verify it:  scripts/release/verify-mac-dmg.sh \"$DMG\""
if [ "$MODE" = development ]; then
  note "This is a DEVELOPMENT build: not Developer ID-signed, not notarized, not distributable."
elif [ "$NOTARIZE" = 0 ]; then
  note "Developer ID-signed but NOT notarized: Gatekeeper blocks it on other Macs until it's notarized (--notarize)."
fi

#!/bin/bash
# Check a Moonlid disk image the way a careful recipient would, without
# changing anything: mounts it read-only, then reports what passes and fails.
#
#   scripts/release/verify-mac-dmg.sh Moonlid-<version>[...].dmg [--require-distributable]
#
# Integrity (any FAIL here exits 1):
#   checksum file next to the image, hdiutil verify, image format; the app, the
#   /Applications link, the GPL text, the third-party notices, the source
#   pointer (repository + commit), the README and build record; every Mach-O
#   file's signature, one team across all code, hardened runtime on every
#   executable, entitlements, the provisioning profile, no update feed, the
#   bundled runtime's notices, no builder home-folder paths in the code.
#
# Distribution (reported as UNMET when not met; with --require-distributable
# an UNMET exits 1):
#   Developer ID on all code, secure timestamps, no get-task-allow, a signed
#   image, a stapled notarization ticket and Gatekeeper's assessment of the
#   image and the app. A development build is expected to leave these UNMET;
#   the report says so instead of pretending otherwise.
#
# Run it from a Moonlid checkout to also compare the notices with the commit
# the image names and to check that commit is on a pushed branch.
set -euo pipefail

. "$(cd "$(dirname "$0")" && pwd -P)/lib.sh"

DMG="" REQUIRE_DIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --require-distributable) REQUIRE_DIST=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) DMG="$1" ;;
  esac
  shift
done
[ -n "$DMG" ] || die "usage: $0 IMAGE.dmg [--require-distributable]"
[ -f "$DMG" ] || die "no such file: $DMG"
DMG="$(cd "$(dirname "$DMG")" && pwd -P)/$(basename "$DMG")"

FAILS=0 UNMET=0 WARNS=0
result() { # result STATUS CHECK DETAIL
  printf '%-6s %-34s %s\n' "$1" "$2" "${3:-}"
  case "$1" in FAIL) FAILS=$((FAILS + 1)) ;; UNMET) UNMET=$((UNMET + 1)) ;; WARN) WARNS=$((WARNS + 1)) ;; esac
}
pass()  { result PASS  "$@"; }
fail()  { result FAIL  "$@"; }
unmet() { result UNMET "$@"; }
wrn()   { result WARN  "$@"; }
info()  { result INFO  "$@"; }
section() { printf '\n[%s]\n' "$1"; }
first_line() { head -1 | sed "s#$MNT/##g"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/moonlid-verify.XXXXXX")"
MNT="$TMP/mnt"
ATTACHED=0
cleanup() {
  if [ "$ATTACHED" = 1 ]; then hdiutil detach "$MNT" -quiet >/dev/null 2>&1 || hdiutil detach "$MNT" -force -quiet >/dev/null 2>&1 || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

printf 'Moonlid disk image check: %s\n' "$(basename "$DMG")"
printf 'size %s bytes, on macOS %s, %s\n' "$(stat -f %z "$DMG")" "$(sw_vers -productVersion)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ---------- the image ----------
section "Image"
SUM="$DMG.sha256"
if [ -f "$SUM" ]; then
  if ( cd "$(dirname "$DMG")" && shasum -a 256 -c "$(basename "$SUM")" >/dev/null 2>&1 ); then
    pass "checksum" "SHA-256 $(cut -d' ' -f1 "$SUM") matches $(basename "$SUM")"
  else
    fail "checksum" "the image doesn't match $(basename "$SUM")"
  fi
else
  fail "checksum" "no $(basename "$SUM") next to the image"
fi
if hdiutil verify "$DMG" > "$TMP/verify.txt" 2>&1; then pass "hdiutil verify" "checksums inside the image are valid"; else fail "hdiutil verify" "$(tail -1 "$TMP/verify.txt")"; fi
FORMAT="$(hdiutil imageinfo "$DMG" 2>/dev/null | sed -n 's/^Format: //p' | head -1)"
case "$FORMAT" in UDZO) pass "image format" "UDZO (read-only, zlib-compressed UDIF)" ;; *) wrn "image format" "${FORMAT:-unknown} (Apple recommends UDZO for notarized disk images)" ;; esac

hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -noverify -mountpoint "$MNT" > "$TMP/attach.txt" 2>&1 || { cat "$TMP/attach.txt" >&2; die "couldn't mount the image read-only"; }
ATTACHED=1
APP="$MNT/Moonlid.app"

# ---------- what's in it ----------
section "Contents"
if [ -d "$APP" ]; then pass "Moonlid.app" "present"; else fail "Moonlid.app" "missing"; fi
if [ -L "$MNT/Applications" ] && [ "$(readlink "$MNT/Applications")" = /Applications ]; then pass "Applications link" "-> /Applications"; else fail "Applications link" "missing or not a link to /Applications"; fi
LIC="$MNT/LICENSE.txt"
if [ -f "$LIC" ] && grep -q 'GNU GENERAL PUBLIC LICENSE' "$LIC" && grep -q 'Version 3, 29 June 2007' "$LIC" && grep -q 'END OF TERMS AND CONDITIONS' "$LIC"; then
  pass "GPL-3.0 text" "LICENSE.txt, complete ($(wc -l < "$LIC" | tr -d ' ') lines)"
else fail "GPL-3.0 text" "LICENSE.txt missing or incomplete"; fi
NOT="$MNT/THIRD_PARTY_NOTICES.txt"
if [ -f "$NOT" ]; then
  missing=""
  for w in MeowDisplay OpenDisplay Freefall Sparkle swift-crypto CPython 'Not affiliated'; do grep -q "$w" "$NOT" || missing="$missing $w"; done
  if [ -z "$missing" ]; then pass "third-party notices" "THIRD_PARTY_NOTICES.txt names upstream, bundled parts, non-affiliation"; else fail "third-party notices" "doesn't mention:$missing"; fi
else fail "third-party notices" "THIRD_PARTY_NOTICES.txt missing"; fi
LD="$MNT/Licenses"
if [ -f "$LD/PACKAGES.txt" ]; then
  nolic=""; npk=0
  for d in "$LD"/*/; do
    [ -d "$d" ] || continue
    npk=$((npk + 1))
    ls "$d" | grep -qiE '^(LICENSE|COPYING)' || nolic="$nolic $(basename "$d")"
  done
  apache_notice=1
  for d in "$LD"/*/; do
    [ -d "$d" ] || continue
    if grep -qs 'Apache License' "$d"/LICENSE* && ! ls "$d" | grep -q '^NOTICE'; then apache_notice=0; fi
  done
  if [ "$npk" -gt 0 ] && [ -z "$nolic" ] && [ "$apache_notice" = 1 ]; then pass "package licenses (Licenses/)" "$npk packages: $(cd "$LD" && ls -d */ | tr -d '/' | tr '\n' ' ')with LICENSE/NOTICE"
  else fail "package licenses (Licenses/)" "missing license or NOTICE:${nolic:- an Apache NOTICE}"; fi
else fail "package licenses (Licenses/)" "Licenses/PACKAGES.txt missing"; fi
SRCF="$MNT/SOURCE.txt"
SRC_COMMIT="" SRC_URL=""
if [ -f "$SRCF" ]; then
  SRC_URL="$(sed -n 's/^  Repository: //p' "$SRCF" | head -1)"
  SRC_COMMIT="$(sed -n 's/^  Commit: *\([0-9a-f]\{40\}\)$/\1/p' "$SRCF" | head -1)"
  case "$SRC_URL" in
    https://*) [ -n "$SRC_COMMIT" ] && pass "source pointer" "SOURCE.txt: $SRC_URL @ ${SRC_COMMIT:0:12}" || fail "source pointer" "SOURCE.txt has no full commit hash" ;;
    *) fail "source pointer" "SOURCE.txt has no https repository URL" ;;
  esac
else fail "source pointer" "SOURCE.txt missing"; fi
if [ -f "$MNT/README-NOT-DISTRIBUTABLE.txt" ]; then KIND=development; pass "README" "README-NOT-DISTRIBUTABLE.txt (development image)"
elif [ -f "$MNT/README.txt" ]; then KIND=distribution; pass "README" "README.txt"
else KIND=unknown; fail "README" "neither README.txt nor README-NOT-DISTRIBUTABLE.txt"; fi
BI="$MNT/BUILD-INFO.txt"
if [ -f "$BI" ]; then
  BI_COMMIT="$(sed -n 's/^commit=//p' "$BI")"
  if [ -n "$SRC_COMMIT" ] && [ "$BI_COMMIT" = "$SRC_COMMIT" ]; then pass "build record" "BUILD-INFO.txt names the same commit"; else fail "build record" "BUILD-INFO.txt commit ($BI_COMMIT) differs from SOURCE.txt"; fi
else fail "build record" "BUILD-INFO.txt missing"; fi
EXTRA="$(cd "$MNT" && ls -A | grep -v -x -E 'Moonlid.app|Applications|LICENSE.txt|THIRD_PARTY_NOTICES.txt|Licenses|SOURCE.txt|BUILD-INFO.txt|README.txt|README-NOT-DISTRIBUTABLE.txt|\.fseventsd|\.Trashes' || true)"
[ -z "$EXTRA" ] && pass "nothing else" "no unexpected files at the top level" || wrn "nothing else" "also contains: $(printf '%s' "$EXTRA" | tr '\n' ' ')"

# Against the checkout this script lives in, when it has that commit.
REPO="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$REPO" ] && [ -n "$SRC_COMMIT" ] && git -C "$REPO" cat-file -e "$SRC_COMMIT^{commit}" 2>/dev/null; then
  if git -C "$REPO" show "$SRC_COMMIT:LICENSE" | cmp -s - "$LIC"; then pass "LICENSE = commit's" "identical to LICENSE at ${SRC_COMMIT:0:12}"; else fail "LICENSE = commit's" "differs from LICENSE at ${SRC_COMMIT:0:12}"; fi
  if git -C "$REPO" show "$SRC_COMMIT:THIRD_PARTY_NOTICES.md" | cmp -s - "$NOT"; then pass "notices = commit's" "identical to THIRD_PARTY_NOTICES.md at ${SRC_COMMIT:0:12}"; else fail "notices = commit's" "differs from THIRD_PARTY_NOTICES.md at ${SRC_COMMIT:0:12}"; fi
  if [ -n "$(git -C "$REPO" branch -r --contains "$SRC_COMMIT" 2>/dev/null)" ]; then pass "source published" "commit is on a pushed branch ($(git -C "$REPO" branch -r --contains "$SRC_COMMIT" | head -1 | tr -d ' '))"
  else unmet "source published" "commit ${SRC_COMMIT:0:12} is on no origin/* branch: push it before giving this image to anyone (GPL-3.0 s6)"; fi
else
  info "source vs checkout" "this checkout doesn't have the commit; skipped the byte comparison"
fi

[ -d "$APP" ] || { printf '\nNo app to check. %s FAIL\n' "$FAILS"; exit 1; }

# ---------- the app ----------
section "App"
PL="$APP/Contents/Info.plist"
pget() { /usr/libexec/PlistBuddy -c "Print :$1" "$PL" 2>/dev/null || true; }
BUNDLE_ID="$(pget CFBundleIdentifier)"
VER="$(pget CFBundleShortVersionString)"; BLD="$(pget CFBundleVersion)"
info "identity" "$BUNDLE_ID, version $VER ($BLD), macOS $(pget LSMinimumSystemVersion)+, $(lipo -archs "$APP/Contents/MacOS/Moonlid" 2>/dev/null)"
if [ -f "$BI" ] && grep -q "^Moonlid $VER (build $BLD)$" "$BI"; then pass "version" "Info.plist matches BUILD-INFO.txt"; else fail "version" "Info.plist $VER ($BLD) doesn't match BUILD-INFO.txt"; fi
if [ -z "$(pget SUFeedURL)" ] && [ -z "$(pget SUPublicEDKey)" ]; then pass "no update feed" "no SUFeedURL/SUPublicEDKey: can't take MeowDisplay updates"; else fail "no update feed" "Sparkle feed or key present"; fi

# Every Mach-O file, with its signature details.
find "$APP" -type f -print0 | while IFS= read -r -d '' f; do
  case "$(/usr/bin/file -b "$f")" in
    *Mach-O*executable*) printf 'exe\t%s\n' "$f" ;;
    *Mach-O*) printf 'lib\t%s\n' "$f" ;;
  esac
done > "$TMP/macho.txt"
N_CODE="$(wc -l < "$TMP/macho.txt" | tr -d ' ')"
N_EXE="$(grep -c '^exe' "$TMP/macho.txt" || true)"
info "code inventory" "$N_CODE Mach-O files ($N_EXE executables)"

if codesign --verify --deep --strict --verbose=2 "$APP" > "$TMP/deep.txt" 2>&1; then pass "codesign --deep --strict" "the app and its nested bundles verify"
else fail "codesign --deep --strict" "$(grep -v '^--' "$TMP/deep.txt" | first_line)"; fi

: > "$TMP/bad.txt"; : > "$TMP/authority.txt"; : > "$TMP/teams.txt"; : > "$TMP/noruntime.txt"; : > "$TMP/nots.txt"; : > "$TMP/gta.txt"; : > "$TMP/dlv.txt"; : > "$TMP/ents.txt"
while IFS=$'\t' read -r kind f; do
  rel="${f#"$APP"/}"
  codesign --verify --strict "$f" >/dev/null 2>&1 || echo "$rel" >> "$TMP/bad.txt"
  d="$(codesign -d -vv "$f" 2>&1 || true)"
  a="$(printf '%s\n' "$d" | sed -n 's/^Authority=//p' | head -1)"
  [ -n "$a" ] || { printf '%s\n' "$d" | grep -q 'Signature=adhoc' && a=adhoc || a=unsigned; }
  printf '%s\n' "${a%%:*}" >> "$TMP/authority.txt"
  printf '%s\n' "$d" | sed -n 's/^TeamIdentifier=//p' >> "$TMP/teams.txt"
  printf '%s\n' "$d" | grep -q '^Timestamp=' || echo "$rel" >> "$TMP/nots.txt"
  if [ "$kind" = exe ]; then
    printf '%s\n' "$d" | grep -q 'flags=.*runtime' || echo "$rel" >> "$TMP/noruntime.txt"
    e="$(codesign -d --entitlements - --xml "$f" 2>/dev/null || true)"
    if [ -n "$e" ]; then
      printf '%s' "$e" | grep -q 'com.apple.security.get-task-allow' && echo "$rel" >> "$TMP/gta.txt"
      printf '%s' "$e" | grep -q 'disable-library-validation' && echo "$rel" >> "$TMP/dlv.txt"
      keys="$(printf '%s' "$e" | plutil -p - 2>/dev/null | sed -n 's/^  "\([^"]*\)" => .*/\1/p' | tr '\n' ' ')"
      [ -z "$keys" ] || printf '%s: %s\n' "$rel" "$keys" >> "$TMP/ents.txt"
    fi
  fi
done < "$TMP/macho.txt"

if [ -s "$TMP/bad.txt" ]; then fail "every Mach-O verifies" "$(wc -l < "$TMP/bad.txt" | tr -d ' ') don't, e.g. $(head -1 "$TMP/bad.txt")"; else pass "every Mach-O verifies" "$N_CODE/$N_CODE pass codesign --verify --strict"; fi
AUTH="$(sort "$TMP/authority.txt" | uniq -c | awk '{ c=$1; $1=""; printf "%s%s x%s", (NR>1?", ":""), substr($0,2), c }')"
TEAMS="$(sort -u "$TMP/teams.txt" | grep -v '^not set$' || true)"
if [ "$(printf '%s\n' "$TEAMS" | grep -c . || true)" = 1 ]; then pass "one team" "all code signed by team $(mask "$TEAMS")"; else fail "one team" "teams: $(printf '%s' "$TEAMS" | while read -r t; do printf '%s ' "$(mask "$t")"; done)"; fi
info "signed by" "$AUTH"
if [ -s "$TMP/noruntime.txt" ]; then fail "hardened runtime" "$(wc -l < "$TMP/noruntime.txt" | tr -d ' ') executables without it, e.g. $(head -1 "$TMP/noruntime.txt")"; else pass "hardened runtime" "all $N_EXE executables"; fi
if [ -s "$TMP/dlv.txt" ]; then wrn "library validation" "disabled for: $(tr '\n' ' ' < "$TMP/dlv.txt")"; else pass "library validation" "no executable disables it"; fi
while IFS= read -r line; do info "entitlements" "$line"; done < "$TMP/ents.txt"

PROF="$APP/Contents/embedded.provisionprofile"
NEEDS_PROFILE=0
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -qE 'keychain-access-groups|com.apple.application-identifier' && NEEDS_PROFILE=1
if [ -f "$PROF" ] && security cms -D -i "$PROF" > "$TMP/profile.plist" 2>/dev/null; then
  if [ "$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$TMP/profile.plist" 2>/dev/null)" = true ]; then PTYPE="Developer ID"; else PTYPE="development ($(/usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$TMP/profile.plist" 2>/dev/null | grep -c '^    ' || true) devices)"; fi
  PEXP="$(/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' "$TMP/profile.plist" 2>/dev/null || true)"
  if /usr/libexec/PlistBuddy -c 'Print :Entitlements:keychain-access-groups' "$TMP/profile.plist" >/dev/null 2>&1; then
    pass "provisioning profile" "$PTYPE profile authorizes keychain-access-groups; expires $PEXP"
  else fail "provisioning profile" "$PTYPE profile doesn't authorize keychain-access-groups"; fi
elif [ "$NEEDS_PROFILE" = 1 ]; then
  fail "provisioning profile" "none, but the app claims restricted entitlements (keychain-access-groups): macOS won't honor them"; PTYPE=none
else
  info "provisioning profile" "none (the app claims no restricted entitlement)"; PTYPE=none
fi

if [ -d "$APP/Contents/Resources/Freefall" ]; then
  FF="$APP/Contents/Resources/Freefall"
  okn=""
  for f in LICENSE NOTICE.txt manifest.json SKYDIVE_BUNDLE.json; do [ -f "$FF/$f" ] || okn="$okn $f"; done
  ls "$FF"/python/lib/python3.*/LICENSE.txt >/dev/null 2>&1 || okn="$okn python/LICENSE.txt"
  if [ -z "$okn" ]; then pass "Freefall notices" "LICENSE, NOTICE.txt, CPython LICENSE.txt, manifest.json"; else fail "Freefall notices" "missing:$okn"; fi
  NOLIC=""
  for d in "$FF"/python/lib/python3.*/site-packages/*.dist-info; do
    ls "$d" | grep -qiE 'licen|copying|notice' || NOLIC="$NOLIC $(basename "$d" .dist-info)"
  done
  if [ -z "$NOLIC" ]; then pass "package licenses" "every bundled Python package carries its license"
  else info "package licenses" "no license file in:$NOLIC (pyobjc's MIT text is in pyobjc_framework_cocoa; onnxruntime's in its package folder)"; fi
  info "Freefall runtime" "$(lipo -archs "$FF/python/bin/python3" 2>/dev/null) only: Freefall runs on Apple silicon Macs"
else
  info "Freefall runtime" "not included in this build"
fi

# Home-folder paths compiled into the code (privacy). In Moonlid's own code
# (built here) they would be the builder's; inside the bundled runtime they come
# from third-party prebuilt wheels and are reported, not judged.
OWN=0 OWNFILES="" THIRD=0 THIRDFILES=0
while IFS=$'\t' read -r kind f; do
  n="$( { LC_ALL=C grep -a -o -E '/Users/[A-Za-z0-9._-]+/' "$f" 2>/dev/null || true; } | { grep -v -x -E '/Users/(Shared|runner|admin)/' || true; } | wc -l | tr -d ' ')"
  [ "$n" -gt 0 ] || continue
  case "${f#"$APP"/}" in
    Contents/Resources/Freefall/*) THIRD=$((THIRD + n)); THIRDFILES=$((THIRDFILES + 1)) ;;
    *) OWN=$((OWN + n)); OWNFILES="$OWNFILES ${f#"$APP"/}" ;;
  esac
done < "$TMP/macho.txt"
if [ "$OWN" = 0 ]; then pass "no builder paths" "no /Users/<name>/ strings in Moonlid's own code"; else wrn "no builder paths" "$OWN in:$OWNFILES"; fi
[ "$THIRD" = 0 ] || info "third-party build paths" "$THIRD /Users/... strings in $THIRDFILES prebuilt Freefall runtime files (left by their upstream builds)"

# ---------- distribution ----------
section "Distribution (Developer ID + notarization)"
N_DEVID="$(grep -c '^Developer ID Application$' "$TMP/authority.txt" || true)"
if [ "$N_DEVID" = "$N_CODE" ]; then pass "Developer ID signature" "all $N_CODE Mach-O files"; else unmet "Developer ID signature" "$((N_CODE - N_DEVID)) of $N_CODE Mach-O files aren't Developer ID-signed ($AUTH)"; fi
if [ -s "$TMP/nots.txt" ]; then unmet "secure timestamp" "$(wc -l < "$TMP/nots.txt" | tr -d ' ') of $N_CODE without one (notarization requires it)"; else pass "secure timestamp" "all $N_CODE"; fi
if [ -s "$TMP/gta.txt" ]; then unmet "no get-task-allow" "claimed by: $(tr '\n' ' ' < "$TMP/gta.txt")(notarization rejects it)"; else pass "no get-task-allow" "no executable claims it"; fi
if [ "$PTYPE" = "Developer ID" ]; then pass "Developer ID profile" "embedded"
elif [ "$NEEDS_PROFILE" = 1 ]; then unmet "Developer ID profile" "embedded profile is $PTYPE; the app's keychain-access-groups needs a Developer ID one"
else info "Developer ID profile" "not needed (no restricted entitlements)"; fi
DMGSIG="$(codesign -d -vv "$DMG" 2>&1 || true)"
if printf '%s' "$DMGSIG" | grep -q '^Authority=Developer ID Application'; then pass "image signed" "Developer ID Application$(printf '%s' "$DMGSIG" | grep -q '^Timestamp=' && echo ', timestamped')"
else unmet "image signed" "$(printf '%s' "$DMGSIG" | grep -q 'not signed at all' && echo 'the disk image is unsigned' || printf '%s' "$DMGSIG" | sed -n 's/^Authority=//p' | head -1)"; fi
if xcrun stapler validate "$DMG" > "$TMP/staple-dmg.txt" 2>&1; then pass "ticket stapled (image)" "stapler validate: worked"; else unmet "ticket stapled (image)" "$(grep -v '^Processing' "$TMP/staple-dmg.txt" | head -1 | sed "s#$(dirname "$DMG")/##")"; fi
if xcrun stapler validate "$APP" > "$TMP/staple-app.txt" 2>&1; then pass "ticket stapled (app)" "stapler validate: worked"; else info "ticket stapled (app)" "$(grep -v '^Processing' "$TMP/staple-app.txt" | head -1 | sed "s#$MNT/##") (fine when the image carries the ticket)"; fi
spctl --assess --type open --context context:primary-signature -vv "$DMG" > "$TMP/spctl-dmg.txt" 2>&1 && SPD=0 || SPD=$?
SPD_TXT="$(sed "s#$DMG: ##; s#$(dirname "$DMG")/##; s/origin=\([^:]*\): .*/origin=\1 (signer name withheld)/" "$TMP/spctl-dmg.txt" | tr '\n' ' ')"
if [ "$SPD" = 0 ]; then pass "Gatekeeper: image" "$SPD_TXT"; else unmet "Gatekeeper: image" "$SPD_TXT"; fi
spctl --assess --type execute -vv "$APP" > "$TMP/spctl-app.txt" 2>&1 && SPA=0 || SPA=$?
SPA_TXT="$(sed "s#$APP: ##; s#$MNT/##g; s/origin=\([^:]*\): .*/origin=\1 (signer name withheld)/" "$TMP/spctl-app.txt" | tr '\n' ' ')"
if [ "$SPA" = 0 ] && grep -q 'Notarized Developer ID' "$TMP/spctl-app.txt"; then pass "Gatekeeper: app" "$SPA_TXT"
elif [ "$SPA" = 0 ]; then unmet "Gatekeeper: app" "accepted, but not as notarized Developer ID: $SPA_TXT"
else unmet "Gatekeeper: app" "$SPA_TXT"; fi
if grep -q 'Notarized Developer ID' "$TMP/spctl-app.txt" "$TMP/spctl-dmg.txt" 2>/dev/null; then pass "notarized" "Gatekeeper reports a notarized Developer ID"; else unmet "notarized" "not notarized"; fi

# ---------- verdict ----------
printf '\nSummary: %s FAIL, %s WARN, %s distribution requirement(s) UNMET (%s image)\n' "$FAILS" "$WARNS" "$UNMET" "$KIND"
if [ "$UNMET" = 0 ] && [ "$FAILS" = 0 ]; then
  printf 'Distributable: YES (Developer ID-signed, notarized, stapled, accepted by Gatekeeper)\n'
else
  printf 'Distributable: NO'
  [ "$KIND" != development ] || printf ' (expected: this is a development build)'
  printf '\n'
fi
[ "$FAILS" = 0 ] || exit 1
[ "$REQUIRE_DIST" = 0 ] || [ "$UNMET" = 0 ] || exit 1
exit 0

#!/bin/bash
# Archive the iPhone/iPad app for release and check it locally, as far as that
# is possible without an App Store Connect account: nothing is uploaded, no
# certificate or profile is created, no tester is invited.
#
#   scripts/release/archive-ios.sh [--version X.Y.Z] [--build-number N] [--skip-archive]
#
#   1. Exports commit HEAD (git archive), generates the project and archives
#      OpenSidecariOS in Release for generic iOS, signed the way this Mac can
#      (with a free Personal Team: Apple Development, a development profile).
#   2. Checks the archive: bundle ID, CFBundleShortVersionString and
#      CFBundleVersion, SDK, the privacy manifest (PrivacyInfo.xcprivacy) and
#      the required-reason APIs the binary references, purpose strings for the
#      protected resources it uses, export compliance, entitlements, App
#      Transport Security, the App Store icon, architectures and signing.
#   3. Tries a LOCAL App Store Connect export (ExportOptions-AppStoreConnect
#      template, destination "export", no -allowProvisioningUpdates), which
#      can't contact Apple. With no Apple Distribution certificate and App
#      Store profile it fails, and the report records exactly why.
#
# PASS/FAIL are about the archive itself; UNMET marks what App Store Connect
# or TestFlight needs that this account can't provide. --skip-archive re-checks
# the last archive (and its commit). Output: ~/Library/Caches/Moonlid/v02-release/ios (and logs).
# The TestFlight steps that need the owner: docs/release/testflight.md.
set -euo pipefail

. "$(cd "$(dirname "$0")" && pwd -P)/lib.sh"

VERSION_OVERRIDE="" BUILD_OVERRIDE="" SKIP_ARCHIVE=0 LOG_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version) shift; VERSION_OVERRIDE="${1:-}" ;;
    --build-number) shift; BUILD_OVERRIDE="${1:-}" ;;
    --skip-archive) SKIP_ARCHIVE=1 ;;
    --log-dir) shift; LOG_DIR="${1:-}" ;;
    --no-background) RELEASE_BACKGROUND=0 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

ROOT="${MOONLID_RELEASE_ROOT:-$HOME/Library/Caches/Moonlid/v02-release}"
LOG_DIR="${LOG_DIR:-$ROOT/logs}"
SRC="$ROOT/src-ios"
DD="$ROOT/DD-ios"
# Its own package clones, so it can run while the Mac build uses $ROOT/SourcePackages.
PKGS="$ROOT/SourcePackages-ios"
WORK="$ROOT/ios"
ARCHIVE="$WORK/Moonlid-iOS.xcarchive"
if [ ! -d "$PKGS" ] && [ -d "$ROOT/SourcePackages" ]; then cp -cR "$ROOT/SourcePackages" "$PKGS" 2>/dev/null || cp -R "$ROOT/SourcePackages" "$PKGS"; fi
mkdir -p "$WORK" "$LOG_DIR" "$PKGS"
LOG_DIR="$(cd "$LOG_DIR" && pwd -P)"
TEMPLATE="$(cd "$(dirname "$0")" && pwd -P)/ExportOptions-AppStoreConnect.template.plist"

step "Preflight"
for t in git xcodebuild xcodegen codesign plutil security; do need_tool "$t" "Install Xcode (and XcodeGen: brew install xcodegen)."; done
REPO="$(release_repo)"
load_env "$REPO"
REV=HEAD
if [ "$SKIP_ARCHIVE" = 1 ]; then
  [ -f "$WORK/archive.commit" ] && [ -d "$ARCHIVE" ] || die "--skip-archive: no previous archive here; run once without it"
  REV="$(cat "$WORK/archive.commit")"
fi
repo_facts "$REPO" "$REV"
resolve_version "$REPO" "$VERSION_OVERRIDE" "$REV"
resolve_build_number "$REPO" "$BUILD_OVERRIDE" "$REV"
xcode_facts
EXPECTED_ID="$BUNDLE_ID_PREFIX.ios"
ok "Moonlid for iOS $MARKETING_VERSION ($BUILD_NUMBER) from $COMMIT_SHORT, Xcode $XCODE_VERSION ($XCODE_BUILD), team $(mask "$DEVELOPMENT_TEAM")"
[ "$DIRTY" = 0 ] || warn "uncommitted changes are NOT in this archive (it uses commit $COMMIT_SHORT)"
[ "$SKIP_ARCHIVE" = 0 ] || note "re-checking the archive of $COMMIT_SHORT"

TS="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$LOG_DIR/ios-$MARKETING_VERSION-$BUILD_NUMBER-$TS"
mkdir -p "$LOG"
REPORT="$LOG/ios-archive-report.txt"
export SOURCE_DATE_EPOCH="$COMMIT_EPOCH" ZERO_AR_DATE=1

if [ "$SKIP_ARCHIVE" = 0 ]; then
  FREE="$(free_gb "$ROOT")"
  [ "$FREE" -ge 5 ] || die "only ${FREE} GB free; an iOS archive needs about 5 GB"
  step "Exporting commit $COMMIT_SHORT and generating the project"
  export_source "$REPO" "$SRC" "$LOG/generate.log"
  step "Archiving OpenSidecariOS (Release, generic iOS, clean derived data)"
  rm -rf "$DD" "$ARCHIVE" "$WORK/archive.commit"
  PREFIX_MAPS=()
  while IFS= read -r s; do PREFIX_MAPS+=("$s"); done < <(prefix_map_settings)
  set +e
  ( cd "$SRC" && bg xcodebuild archive \
      -project MeowDisplay.xcodeproj -scheme OpenSidecariOS -configuration Release \
      -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
      -derivedDataPath "$DD" -clonedSourcePackagesDirPath "$PKGS" -allowProvisioningUpdates \
      DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" MARKETING_VERSION="$MARKETING_VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
      "${PREFIX_MAPS[@]}" ) > "$LOG/xcodebuild-archive.log" 2>&1
  STATUS=$?
  set -e
  mask_log "$LOG/xcodebuild-archive.log"
  if [ "$STATUS" != 0 ]; then
    grep -E 'error:|provisioning|No Account|requires a development team|App ID' "$LOG/xcodebuild-archive.log" | head -15 | scrub_home | tee "$LOG/archive-errors.txt" >&2
    die "the archive failed (log: $LOG/xcodebuild-archive.log)"
  fi
  printf '%s\n' "$COMMIT" > "$WORK/archive.commit"
  ok "$(printf '%s' "$ARCHIVE" | scrub_home)"
fi
[ -d "$ARCHIVE" ] || die "no archive at $ARCHIVE (run without --skip-archive)"

# ---------- checks ----------
# The profile (device IDs) and entitlements (team ID) are read from a private
# temporary folder, not kept with the logs.
PRIV="$(mktemp -d "${TMPDIR:-/tmp}/moonlid-ios-check.XXXXXX")"
trap 'rm -rf "$PRIV"' EXIT
FAILS=0 UNMET=0 WARNS=0
result() {
  printf '%-6s %-30s %s\n' "$1" "$2" "${3:-}" | tee -a "$REPORT"
  case "$1" in FAIL) FAILS=$((FAILS + 1)) ;; UNMET) UNMET=$((UNMET + 1)) ;; WARN) WARNS=$((WARNS + 1)) ;; esac
}
pass() { result PASS "$@"; }; fail() { result FAIL "$@"; }; unmet() { result UNMET "$@"; }; wrn() { result WARN "$@"; }; info() { result INFO "$@"; }
section() { printf '\n[%s]\n' "$1" | tee -a "$REPORT"; }
: > "$REPORT"
printf 'Moonlid iOS archive check: %s (build %s), commit %s, %s\n' "$MARKETING_VERSION" "$BUILD_NUMBER" "$COMMIT_SHORT" "$TS" >> "$REPORT"

APP_REL="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:ApplicationPath' "$ARCHIVE/Info.plist" 2>/dev/null || true)"
APP="$ARCHIVE/Products/$APP_REL"
[ -n "$APP_REL" ] && [ -d "$APP" ] || die "the archive isn't an iOS App Archive (no ApplicationProperties:ApplicationPath)"
PL="$APP/Info.plist"
pget() { /usr/libexec/PlistBuddy -c "Print :$1" "$PL" 2>/dev/null || true; }
EXE="$APP/$(pget CFBundleExecutable)"

section "Identity and version"
pass "archive type" "iOS App Archive: Products/$APP_REL"
BID="$(pget CFBundleIdentifier)"
if [ "$BID" = "$EXPECTED_ID" ]; then pass "bundle ID" "$BID (BUNDLE_ID_PREFIX.ios)"; else fail "bundle ID" "$BID, expected $EXPECTED_ID"; fi
case "$BID" in
  local.*|com.example.*) wrn "bundle ID for the store" "'${BID%%.*}.' prefix: App Store Connect needs an explicit App ID registered by the paid team, and the bundle ID can't change after the first upload. Pick the permanent one (e.g. com.<owner>.moonlid.ios) first" ;;
esac
SV="$(pget CFBundleShortVersionString)"; BV="$(pget CFBundleVersion)"
if [ "$SV" = "$MARKETING_VERSION" ] && printf '%s' "$SV" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$'; then pass "CFBundleShortVersionString" "$SV"; else fail "CFBundleShortVersionString" "'$SV' (expected $MARKETING_VERSION, 1-3 integers)"; fi
if [ "$BV" = "$BUILD_NUMBER" ] && printf '%s' "$BV" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$'; then pass "CFBundleVersion" "$BV (commit count; must grow with every upload of $SV)"; else fail "CFBundleVersion" "'$BV' (expected $BUILD_NUMBER, 1-3 integers)"; fi
[ "$(pget CFBundleDisplayName)" = Moonlid ] && pass "display name" "Moonlid" || fail "display name" "'$(pget CFBundleDisplayName)'"
info "minimum iOS" "$(pget MinimumOSVersion); UIDeviceFamily $(pget UIDeviceFamily | grep -o '[0-9]' | tr '\n' ' ')(1 iPhone, 2 iPad)"
SDK="$(pget DTSDKName)"; SDKV="$(pget DTPlatformVersion)"
if [ "${SDKV%%.*}" -ge 26 ] 2>/dev/null; then pass "SDK" "$SDK, Xcode $(pget DTXcode) (App Store Connect requires the iOS 26 SDK or later since 28 Apr 2026)"; else fail "SDK" "$SDK: App Store Connect requires the iOS 26 SDK or later"; fi
ARCHS="$(lipo -archs "$EXE" 2>/dev/null || true)"
[ "$ARCHS" = arm64 ] && pass "architectures" "arm64" || wrn "architectures" "$ARCHS"
STRAY="$(find "$APP" -type f \( -name '*.dylib' -o -perm -u+x \) ! -path "$EXE" ! -path '*/Frameworks/*.framework/*' -print0 | xargs -0 -n 50 /usr/bin/file 2>/dev/null | grep 'Mach-O' | sed "s#$APP/##" | cut -d: -f1 || true)"
[ -z "$STRAY" ] && pass "no stray code" "only the main executable (packages are linked statically)" || fail "no stray code" "standalone Mach-O files: $STRAY"

section "Privacy"
PM="$APP/PrivacyInfo.xcprivacy"
if [ -f "$PM" ] && plutil -lint -s "$PM"; then
  pass "privacy manifest" "PrivacyInfo.xcprivacy at the bundle root, valid plist"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :NSPrivacyTracking' "$PM" 2>/dev/null)" = false ] && pass "tracking" "NSPrivacyTracking false, $(/usr/libexec/PlistBuddy -c 'Print :NSPrivacyTrackingDomains' "$PM" 2>/dev/null | grep -c '^    ' || true) tracking domains" || wrn "tracking" "NSPrivacyTracking isn't false"
  info "collected data" "$(/usr/libexec/PlistBuddy -c 'Print :NSPrivacyCollectedDataTypes' "$PM" 2>/dev/null | grep -c 'NSPrivacyCollectedDataType ' || true) types declared (App Store Connect's privacy 'nutrition label' must match)"
else
  fail "privacy manifest" "PrivacyInfo.xcprivacy missing or invalid"
fi
DECLARED="$( { plutil -p "$PM" 2>/dev/null || true; } | sed -n 's/.*"NSPrivacyAccessedAPIType" => "NSPrivacyAccessedAPICategory\(.*\)"/\1/p' | sort -u | tr '\n' ' ')"
info "declared API reasons" "${DECLARED:-none}"
# What the binary references, by Apple's required-reason categories (static
# heuristic over imported symbols and selector/key names; a hit means "check",
# not proof of a call from Moonlid's own code).
nm -u "$EXE" 2>/dev/null > "$LOG/imports.txt" || true
LC_ALL=C strings -a "$EXE" > "$LOG/strings.txt" 2>/dev/null || true
has_import() { grep -Eq "^_($1)$" "$LOG/imports.txt"; }
has_string() { grep -Eq "$1" "$LOG/strings.txt"; }
check_category() { # NAME FOUND(0/1) EVIDENCE
  local name="$1" found="$2" ev="$3"
  if [ "$found" = 1 ]; then
    case " $DECLARED " in *" $name "*) pass "reason: $name" "declared; binary references $ev" ;; *) wrn "reason: $name" "binary references $ev but the manifest doesn't declare $name: confirm whether Moonlid calls it, then add a reason" ;; esac
  else
    case " $DECLARED " in *" $name "*) info "reason: $name" "declared; no direct reference found (may come through Swift/Foundation)" ;; esac
  fi
}
f=0; ev=""; for s in stat fstat lstat fstatat getattrlist getattrlistbulk fgetattrlist getattrlistat; do has_import "$s" && { f=1; ev="$ev $s()"; }; done
has_string 'NSFileModificationDate|NSFileCreationDate|NSURLContentModificationDateKey|NSURLCreationDateKey|fileModificationDate' && { f=1; ev="$ev file-date keys"; }
check_category FileTimestamp "$f" "${ev# }"
f=0; ev=""; has_import mach_absolute_time && { f=1; ev="mach_absolute_time()"; }; has_string 'systemUptime' && { f=1; ev="$ev systemUptime"; }
check_category SystemBootTime "$f" "${ev# }"
f=0; ev=""; for s in statfs statvfs fstatfs fstatvfs; do has_import "$s" && { f=1; ev="$ev $s()"; }; done
has_string 'NSURLVolumeAvailableCapacity|NSURLVolumeTotalCapacityKey|NSFileSystemFreeSize|NSFileSystemSize' && { f=1; ev="$ev disk-space keys"; }
check_category DiskSpace "$f" "${ev# }"
f=0; has_string '^activeInputModes$' && f=1; check_category ActiveKeyboards "$f" "activeInputModes"
f=0; { has_import 'OBJC_CLASS_\$_NSUserDefaults' || has_string 'NSUserDefaults'; } && f=1; check_category UserDefaults "$f" "NSUserDefaults"
NESTED_PM="$(cd "$APP" && find . -mindepth 2 -name PrivacyInfo.xcprivacy | sed 's#^\./##' | tr '\n' ' ')"
info "package manifests" "${NESTED_PM:-none} (statically linked packages report their own)"

# Purpose strings for protected resources the binary uses.
otool -L "$EXE" > "$LOG/linked.txt" 2>/dev/null || true
need_purpose() { # KEY WHY
  local v; v="$(pget "$1")"
  if [ -n "$v" ]; then pass "purpose: $1" "$2"; else fail "purpose: $1" "missing; $2 (App Store Connect rejects the upload)"; fi
}
if has_string 'requestRecordPermission|AVAudioSessionCategoryPlayAndRecord|AVAudioSessionCategoryRecord'; then need_purpose NSMicrophoneUsageDescription "live speech records from the microphone"; fi
grep -q 'LocalAuthentication' "$LOG/linked.txt" && need_purpose NSFaceIDUsageDescription "Face ID confirms trusting a device"
grep -q 'Photos.framework' "$LOG/linked.txt" && need_purpose NSPhotoLibraryAddUsageDescription "Save to Device adds to Photos"
grep -Eq 'Network\.framework|libswiftNetwork' "$LOG/linked.txt" && need_purpose NSLocalNetworkUsageDescription "Bonjour and Wi-Fi connections to the Mac"
[ -n "$(pget NSBonjourServices)" ] && pass "Bonjour services" "$(pget NSBonjourServices | tr -d ' \n' | sed 's/Array{//; s/}//')" || fail "Bonjour services" "NSBonjourServices missing"
grep -q 'Speech.framework' "$LOG/linked.txt" && need_purpose NSSpeechRecognitionUsageDescription "speech recognition"
# Location: the CoreLocation framework or its classes. The Swift overlay
# (libswiftCoreLocation, weakly linked when SwiftUI or AVKit pull it in) alone
# doesn't touch location.
if grep -q 'CoreLocation.framework' "$LOG/linked.txt" || has_import 'OBJC_CLASS_\$_CLLocationManager'; then
  need_purpose NSLocationWhenInUseUsageDescription "location"
elif grep -q 'libswiftCoreLocation' "$LOG/linked.txt"; then
  info "location" "only the Swift overlay is linked (weak, pulled in by another framework); no CoreLocation calls, no purpose string needed"
fi
{ has_string '^AVCaptureDevice$' && need_purpose NSCameraUsageDescription "camera"; } || true
[ "$(pget ITSAppUsesNonExemptEncryption)" = false ] && pass "export compliance" "ITSAppUsesNonExemptEncryption = NO (TLS via Apple frameworks only)" || wrn "export compliance" "ITSAppUsesNonExemptEncryption not set: App Store Connect asks on every build"
ATS="$(pget NSAppTransportSecurity)"
if [ -z "$ATS" ]; then pass "App Transport Security" "no exceptions (Network.framework TLS to the Mac isn't subject to ATS)"
elif printf '%s' "$ATS" | grep -q 'NSAllowsArbitraryLoads = true'; then wrn "App Transport Security" "NSAllowsArbitraryLoads: App Review asks for a justification"
else info "App Transport Security" "$(printf '%s' "$ATS" | tr -s ' \n' ' ')"; fi
BG="$(pget UIBackgroundModes | tr -d ' \n' | sed 's/Array{//; s/}//')"
[ -z "$BG" ] || info "background modes" "$BG (App Review: audio is for Picture in Picture of the stream; say so in the review notes)"
[ "$(pget UIRequiresFullScreen)" = true ] && info "UIRequiresFullScreen" "set; Apple deprecated it (still accepted today; iPad resizable windows are a later change)" || true

section "App Store assets"
if [ -f "$APP/Assets.car" ] && xcrun --sdk iphoneos assetutil --info "$APP/Assets.car" > "$LOG/assets.json" 2>/dev/null; then
  if grep -q '"Idiom" : "marketing"' "$LOG/assets.json" || grep -q '"PixelWidth" : 1024' "$LOG/assets.json"; then pass "App Store icon" "1024x1024 marketing icon in Assets.car"; else fail "App Store icon" "no 1024x1024 marketing icon"; fi
else wrn "App Store icon" "couldn't read Assets.car"; fi
[ -n "$(pget CFBundleIcons)" ] && pass "CFBundleIcons" "set (primary icon $(pget CFBundleIconName))" || fail "CFBundleIcons" "missing"

section "Signing (what the archive has vs what App Store Connect needs)"
SIGNER="$( { codesign -d -vv "$APP" 2>&1 || true; } | sed -n 's/^Authority=//p' | head -1)"
TEAM_ID="$( { codesign -d -vv "$APP" 2>&1 || true; } | sed -n 's/^TeamIdentifier=//p')"
codesign --verify --deep --strict "$APP" > "$LOG/codesign-verify.txt" 2>&1 && pass "signature verifies" "codesign --verify --deep --strict" || fail "signature verifies" "$(head -1 "$LOG/codesign-verify.txt")"
case "$SIGNER" in
  "Apple Distribution"*|"iPhone Distribution"*) pass "signing certificate" "Apple Distribution" ;;
  *) unmet "signing certificate" "${SIGNER%%:*} (team $(mask "$TEAM_ID")); App Store Connect needs Apple Distribution, from a paid Apple Developer Program team" ;;
esac
codesign -d --entitlements - --xml "$APP" > "$PRIV/entitlements.plist" 2>/dev/null || true
ENTS="$( { plutil -p "$PRIV/entitlements.plist" 2>/dev/null || true; } | sed -n 's/^  "\([^"]*\)" => \(.*\)/\1=\2/p' | sed -E 's/[A-Z0-9]{10}\./<team>./g; s/"[A-Z0-9]{10}"/"<team>"/g' | tr '\n' ' ')"
info "entitlements" "${ENTS:-none}"
grep -q 'get-task-allow' "$PRIV/entitlements.plist" && grep -A1 'get-task-allow' "$PRIV/entitlements.plist" | grep -q true \
  && unmet "get-task-allow" "true (development); an App Store export re-signs without it" || pass "get-task-allow" "absent/false"
PROF="$APP/embedded.mobileprovision"
if [ -f "$PROF" ] && security cms -D -i "$PROF" > "$PRIV/profile.plist" 2>/dev/null; then
  pp() { /usr/libexec/PlistBuddy -c "Print :$1" "$PRIV/profile.plist" 2>/dev/null || true; }
  NDEV="$(pp ProvisionedDevices | grep -c '^    ' || true)"
  if [ "$NDEV" -gt 0 ]; then
    unmet "provisioning profile" "development profile for $NDEV device(s), expires $(pp ExpirationDate); App Store Connect needs an App Store profile for $BID"
  else pass "provisioning profile" "distribution profile (no device list)"; fi
  [ "$(pp 'Entitlements:application-identifier')" = "$TEAM_ID.$BID" ] && pass "profile App ID" "matches the bundle ID" || fail "profile App ID" "doesn't match $BID"
else fail "provisioning profile" "no embedded.mobileprovision"; fi

TEAMS_JSON="$LOG/xcode-teams.json"
if defaults export com.apple.dt.Xcode - 2>/dev/null | plutil -extract IDEProvisioningTeamByIdentifier json -o "$TEAMS_JSON" - 2>/dev/null; then
  if grep -q '"isFreeProvisioningTeam":false' "$TEAMS_JSON"; then pass "paid team in Xcode" "an Apple Developer Program team is signed in"
  else unmet "paid team in Xcode" "only a free Personal Team is signed in to Xcode: no App Store Connect, Apple Distribution, TestFlight"; fi
  rm -f "$TEAMS_JSON"
else unmet "paid team in Xcode" "no Apple account in Xcode"; fi

section "Local App Store Connect export (no upload, no account changes)"
[ -f "$TEMPLATE" ] || die "missing $TEMPLATE"
EXPORT_OPTS="$PRIV/ExportOptions.plist"
sed -e "s/__TEAM_ID__/$DEVELOPMENT_TEAM/" "$TEMPLATE" > "$EXPORT_OPTS"
plutil -lint -s "$EXPORT_OPTS"
! grep -q '__[A-Z_]*__' "$EXPORT_OPTS" || die "ExportOptions still has a placeholder"
[ "$(/usr/libexec/PlistBuddy -c 'Print :destination' "$EXPORT_OPTS")" = export ] || die "the export options must say destination=export; this script never uploads"
rm -rf "$WORK/export"
set +e
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$EXPORT_OPTS" -exportPath "$WORK/export" > "$LOG/xcodebuild-export.log" 2>&1
STATUS=$?
set -e
rm -f "$EXPORT_OPTS"
mask_log "$LOG/xcodebuild-export.log"
if [ "$STATUS" = 0 ] && ls "$WORK/export"/*.ipa >/dev/null 2>&1; then
  pass "app-store-connect export" "$(ls "$WORK/export"/*.ipa | scrub_home) (not uploaded)"
else
  REASON="$( { grep -E 'error: |couldn.t find any|No signing certificate' "$LOG/xcodebuild-export.log" || true; } | head -3 | sed -E 's/^ +//' | tr '\n' ' ')"
  ASC="$( { sed -n 's/.*\(No provider associated with App Store Connect user\).*/\1/p' "$LOG/xcodebuild-export.log" || true; } | head -1)"
  [ -z "$ASC" ] || REASON="$REASON; App Store Connect: $ASC (the Apple account has no App Store Connect team)"
  unmet "app-store-connect export" "${REASON:-failed, see xcodebuild-export.log}"
fi

printf '\nSummary: %s FAIL, %s WARN, %s App Store Connect requirement(s) UNMET\n' "$FAILS" "$WARNS" "$UNMET" | tee -a "$REPORT"
if [ "$UNMET" = 0 ] && [ "$FAILS" = 0 ]; then printf 'Ready for upload: YES (the owner uploads; this script never does)\n' | tee -a "$REPORT"
else printf 'Ready for upload: NO\n' | tee -a "$REPORT"; fi
note "Report: $REPORT"
note "Archive: $(printf '%s' "$ARCHIVE" | scrub_home)"
[ "$FAILS" = 0 ]

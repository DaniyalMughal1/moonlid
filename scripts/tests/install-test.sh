#!/bin/zsh
# Tests scripts/install.sh's signing checks: an expired, reused, missing or
# damaged iPhone profile, and what is said about it.
#
#   scripts/tests/install-test.sh              every case (several at a time)
#   scripts/tests/install-test.sh NAME...      only these cases
#   INSTALL_SH=/path/to/install.sh scripts/tests/install-test.sh    another copy
#
# Every case gets its own temporary folder: a copy of the installer, a made-up
# .env, build cache, Applications folder and Xcode profile folder, a fixed
# clock (a stand-in `date +%s`), and stand-ins for Xcode's tools. Nothing here reads your
# .env, your profiles or your iPhone, and nothing is built, signed or installed.
# The profiles are real CMS messages, signed by a throwaway key that stays in
# the temporary folder.
set -uo pipefail
emulate -L zsh
setopt null_glob

here=${0:A:h}
installer=${INSTALL_SH:-$here/../install.sh}
installer=${installer:A}

team=TEAM123456 prefix=com.example.moonlid bundle=com.example.moonlid.ios
udid=00000000-000000000000AB1C
now=1800000000            # 2027-01-15 08:00:00 UTC
hour=3600 day=86400

# ---------- fixtures ----------
utc() { date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ'; }

setup_shared() { # one throwaway signing key for the whole run
  shared=$1
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$shared/key.pem" -out "$shared/cert.pem" \
    -days 3650 -subj /CN=fixture 2>/dev/null
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$shared/other.key" -out "$shared/other.pem" \
    -days 3650 -subj /CN=other 2>/dev/null
  /usr/bin/openssl x509 -in "$shared/cert.pem" -outform der -out "$shared/cert.der"
  /usr/bin/openssl x509 -in "$shared/other.pem" -outform der -out "$shared/other.der"
}

# make_profile FILE EXPIRES [team=…] [app=…] [device=…] [cert=…]
make_profile() {
  local file=$1 expires=$2; shift 2
  local p_team=$team p_app=$bundle p_device=$udid p_cert=$shared/cert.der arg
  for arg in "$@"; do
    case $arg in
      team=*) p_team=${arg#*=} ;; app=*) p_app=${arg#*=} ;;
      device=*) p_device=${arg#*=} ;; cert=*) p_cert=${arg#*=} ;;
    esac
  done
  mkdir -p "${file:h}"
  cat > "$file.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Name</key><string>iOS Team Provisioning Profile: $p_app</string>
<key>ApplicationIdentifierPrefix</key><array><string>$p_team</string></array>
<key>TeamIdentifier</key><array><string>$p_team</string></array>
<key>IsXcodeManaged</key><true/>
<key>CreationDate</key><date>$(utc $((expires - 7 * day)))</date>
<key>ExpirationDate</key><date>$(utc "$expires")</date>
<key>ProvisionedDevices</key><array><string>$p_device</string></array>
<key>DeveloperCertificates</key><array><data>$(base64 -i "$p_cert")</data></array>
<key>Entitlements</key><dict><key>application-identifier</key><string>$p_team.$p_app</string></dict>
</dict></plist>
EOF
  /usr/bin/openssl smime -sign -nodetach -binary -outform der -in "$file.plist" \
    -signer "$shared/cert.pem" -inkey "$shared/key.pem" -out "$file" 2>/dev/null
  rm -f "$file.plist"
}

stub() { print -r -- "#!/bin/zsh"$'\n'"$2" > "$box/bin/$1"; chmod +x "$box/bin/$1"; }

make_box() { # a fake checkout and Mac in $box
  box=$1
  mkdir -p "$box"/{repo/scripts,bin,cache,Applications,profiles,xcode,home}
  cp "$installer" "$box/repo/scripts/install.sh"
  print -r -- $'#!/bin/zsh\necho generated' > "$box/repo/generate.sh"; chmod +x "$box/repo/generate.sh"
  print -r -- "DEVELOPMENT_TEAM=$team"$'\n'"BUNDLE_ID_PREFIX=$prefix" > "$box/repo/.env"
  app=$box/cache/build/Build/Products/Release-iphoneos/OpenSidecariOS.app
  issued=$box/xcode/issued.mobileprovision       # what "Apple" issues when Xcode has nothing it can reuse
  phone_state=connected

  stub date '[[ "$*" == "+%s" ]] && { echo $FAKE_NOW; exit 0; }; exec /bin/date "$@"'
  stub sw_vers 'echo 27.0'
  stub uname 'echo arm64'
  stub pmset 'echo "Now drawing from '"'AC Power'"'"'
  stub curl 'exit 7'
  stub system_profiler 'exit 0'
  stub xcodegen 'echo "Version: 2.49.1"'
  stub git 'exit 0'
  stub open 'echo "open $*" >> "$BOX/calls"'
  stub osascript 'echo "osascript $*" >> "$BOX/calls"'
  stub defaults '[[ $1 == export ]] && exit 1; exec /usr/bin/defaults "$@"'
  stub xcode-select 'echo /Applications/Xcode.app/Contents/Developer'
  stub xcodebuild '
case "$*" in
  -version*) echo "Xcode 27.3"; exit 0 ;;
  *-checkFirstLaunchStatus*) exit 0 ;;
esac
a=("$@"); dd=${a[$((${a[(i)-derivedDataPath]} + 1))]}
if [[ "$*" == *OpenSidecarMac* ]]; then
  echo "build mac" >> "$BOX/calls"
  m=$dd/Build/Products/Release/Moonlid.app/Contents; mkdir -p $m/MacOS; echo mac > $m/MacOS/Moonlid
  /usr/bin/defaults write "$m/Info" CFBundleIdentifier '$prefix'.mac; exit 0
fi
echo "build iphone" >> "$BOX/calls"
[[ -e $BOX/build-fails-always ]] && { echo "error: No Account for Team"; exit 65; }
n=$dd/Build/Products/Release-iphoneos/OpenSidecariOS.app; mkdir -p $n
/usr/bin/defaults write "$n/Info" CFBundleIdentifier "$(cat $BOX/xcode/bundle 2>/dev/null || echo '$bundle')"
# Like Xcode: reuse a profile already on this Mac, else have one issued.
have=($BOX/profiles/*.mobileprovision(N))
if (( ! ${#have} )); then
  [[ -e $BOX/reissue-fails ]] && { echo "error: No Account for Team"; exit 65; }
  [[ -f $BOX/xcode/issued.mobileprovision ]] && cp $BOX/xcode/issued.mobileprovision $BOX/profiles/new.mobileprovision
  have=($BOX/profiles/*.mobileprovision(N))
fi
rm -f $n/embedded.mobileprovision
(( ${#have} )) && cp $have[1] $n/embedded.mobileprovision
exit 0'
  stub codesign '
case "$*" in
  *--verify*) [[ -e $BOX/bad-signature && "$*" == *OpenSidecariOS* ]] && { echo "code or signature modified" >&2; exit 1; }; exit 0 ;;
  *--extract-certificates*) for x in "$@"; do [[ $x == --extract-certificates=* ]] && cp "$SHARED/cert.der" "${x#*=}0"; done; exit 0 ;;
  *--entitlements*) print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>application-identifier</key><string>'$team.$bundle'</string></dict></plist>"; exit 0 ;;
  *) echo "TeamIdentifier='$team'" >&2; exit 0 ;;
esac'
  stub xcrun '
[[ $1 == devicectl ]] || exit 1
case "$2 $3 $4" in
  "list devices "*)
    a=("$@"); out=${a[$((${a[(i)--json-output]} + 1))]}
    s=$(cat $BOX/phone 2>/dev/null)
    if [[ -z $s ]]; then echo "{\"result\":{\"devices\":[]}}" > $out; else
      echo "{\"result\":{\"devices\":[{\"hardwareProperties\":{\"udid\":\"'$udid'\",\"reality\":\"physical\",\"platform\":\"iOS\"},\"deviceProperties\":{\"osVersionNumber\":\"26.5.1\",\"developerModeStatus\":\"enabled\",\"name\":\"Phone\"},\"connectionProperties\":{\"tunnelState\":\"$s\",\"pairingState\":\"paired\",\"transportType\":\"wired\"}}]}}" > $out
    fi ;;
  "device info lockState") echo "wake iphone" >> "$BOX/calls"; [[ -s $BOX/phone ]] && echo connected > $BOX/phone ;;
  "device install app") echo "install iphone" >> "$BOX/calls"; [[ -e $BOX/install-fails ]] && { echo "ERROR: install"; exit 1; }; echo "App installed:" ;;
  "device process launch") echo "launch iphone" >> "$BOX/calls"
    [[ -f $BOX/launch-error ]] && { cat $BOX/launch-error; exit 1; }; echo Launched ;;
esac
exit 0'
  print -r -- connected > "$box/phone"
}

run() { # run ARGS… -> $out, $code
  out=$(cd / && env -i HOME="$box/home" USER=tester TMPDIR="${TMPDIR:-/tmp}" TZ=America/Toronto LANG=en_US.UTF-8 \
    PATH="$box/bin:/usr/bin:/bin:/usr/sbin:/sbin" BOX="$box" SHARED="$shared" \
    MOONLID_CACHE="$box/cache" MOONLID_APPLICATIONS="$box/Applications" MOONLID_XCODE_PROFILES="$box/profiles" \
    FAKE_NOW="$now" /bin/zsh "$box/repo/scripts/install.sh" "$@" 2>&1 </dev/null)
  code=$?
}

# cached EXPIRES [make_profile options]: a finished build and the profile Xcode would reuse for it
cached() {
  make_profile "$app/embedded.mobileprovision" "$@"
  /usr/bin/defaults write "$app/Info" CFBundleIdentifier "$bundle"
}
held() { make_profile "$box/profiles/held.mobileprovision" "$@"; }
issues() { make_profile "$issued" "$@"; }

# ---------- assertions ----------
fail() { print -r -- "    ✗ $1"; print -r -- "$out" | sed 's/^/      | /' | tail -45; exit 1; }
has() { [[ "$out" == *"$1"* ]] || fail "expected: $1"; }
hasnt() { [[ "$out" != *"$1"* ]] || fail "didn't expect: $1"; }
exits() { (( code == $1 )) || fail "expected exit $1, got $code"; }
called() { grep -qxF "$1" "$box/calls" 2>/dev/null || fail "expected a call: $1"; }
never() { ! grep -qxF "$1" "$box/calls" 2>/dev/null || fail "didn't expect a call: $1"; }
times() { local n=$(grep -cxF "$1" "$box/calls" 2>/dev/null); (( n == $2 )) || fail "expected $2 × '$1', got $n"; }

# ---------- cases: --check ----------
case_check_expired_one_hour_ago() {
  cached $((now - hour)); run --check
  exits 0; has "STALE"; has "stopped opening on Fri Jan 15, 2027 at 2:00 AM EST (1 hour ago)"
  has "Next: scripts/install.sh --iphone"; hasnt "MISS"; never "build iphone"
}
case_check_expired_days_ago() {
  cached $((now - 5 * day)); run --check
  exits 0; has "STALE"; has "(5 days ago)"; hasnt "MISS"
}
case_check_exact_cutoff_is_expired() { cached $now; run --check; exits 0; has "STALE"; }
case_check_one_second_left_is_not_expired() {
  cached $((now + 1)); run --check; exits 0; hasnt "STALE"; has "less than an hour left"
}
case_check_expiring_soon() { cached $((now + 30 * hour)); run --check; exits 0; hasnt "STALE"; has "30 hours left"; }
case_check_fresh() { cached $((now + 6 * day)); run --check; exits 0; hasnt "STALE"; has "6 days left"; }
case_check_missing_profile() {
  mkdir -p "$app"; run --check
  exits 0; has "has no signing profile"; hasnt "STALE"; hasnt "MISS"
}
case_check_malformed_profile() {
  mkdir -p "$app"; print junk > "$app/embedded.mobileprovision"; run --check
  exits 0; has "can't be read"; hasnt "STALE"; hasnt "MISS"
}
case_check_profile_without_a_date() {
  mkdir -p "$app"; print '<plist version="1.0"><dict><key>Name</key><string>x</string></dict></plist>' > "$box/p"
  /usr/bin/openssl smime -sign -nodetach -binary -outform der -in "$box/p" -signer "$shared/cert.pem" \
    -inkey "$shared/key.pem" -out "$app/embedded.mobileprovision"
  run --check; exits 0; has "can't be read"; hasnt "STALE"
}
case_check_no_build_says_nothing() { run --check; exits 0; hasnt "STALE"; hasnt "signing profile"; }
case_check_still_enforces_prerequisites() {
  cached $((now - hour)); stub xcode-select 'exit 1'; run --check; exits 1; has "MISS"
}

# ---------- cases: --iphone ----------
case_iphone_repairs_an_expired_build() {
  cached $((now - 2 * day)); issues $((now + 7 * day)); run --iphone
  exits 0; called "install iphone"; called "launch iphone"
  has "Renewed: Moonlid now opens until Fri Jan 22, 2027 at 3:00 AM EST"; has "Before: Wed Jan 13, 2027 at 3:00 AM EST"
}
case_iphone_repairs_one_hour_past() {
  cached $((now - hour)); issues $((now + 7 * day)); run --iphone; exits 0; called "install iphone"; has "Renewed:"
}
case_iphone_first_install() {
  issues $((now + 7 * day)); run --iphone
  exits 0; called "install iphone"; has "Moonlid opens until Fri Jan 22, 2027"; hasnt "Renewed"
}
case_iphone_replaces_a_reused_profile() {
  cached $((now + 2 * day)); held $((now + 2 * day)); issues $((now + 7 * day)); run --iphone
  exits 0; times "build iphone" 2; has "Renewed:"
  [[ -n $(print -r -- "$box"/cache/replaced-profiles/*) ]] || fail "the replaced profile wasn't kept"
}
case_iphone_unchanged_is_not_called_renewed() {
  cached $((now + 2 * day)); held $((now + 2 * day)); issues $((now + 2 * day)); run --iphone
  exits 0; called "install iphone"; hasnt "Renewed"; has "Not renewed"; has "Sun Jan 17, 2027 at 3:00 AM EST"
}
case_iphone_failed_reissue_puts_the_profile_back() {
  cached $((now + 2 * day)); held $((now + 2 * day)); touch "$box/reissue-fails"; run --iphone
  exits 0; called "install iphone"; hasnt "Renewed"; has "Not renewed"; has "Xcode > Settings > Accounts"
  [[ -f $box/profiles/held.mobileprovision ]] || fail "the working profile wasn't put back"
  [[ -f $app/embedded.mobileprovision ]] || fail "the working build wasn't put back"
}
case_iphone_fresh_profile_is_left_alone() {
  cached $((now + 6 * day + 12 * hour)); held $((now + 6 * day + 12 * hour)); run --iphone
  exits 0; times "build iphone" 1; hasnt "Renewed"; has "Same deadline as before"
}
case_iphone_leaves_other_apps_profiles_alone() {
  cached $((now + 2 * day)); held $((now + 2 * day)); issues $((now + 7 * day))
  make_profile "$box/profiles/zz-other.mobileprovision" $((now + 2 * day)) app=com.example.other
  run --iphone; [[ -f $box/profiles/zz-other.mobileprovision ]] || fail "another app's profile was moved"
}
case_iphone_remembers_what_was_installed_not_built() {
  # The build renewed, the install failed: the next run still knows the phone has the old one.
  cached $((now - hour)); issues $((now + 7 * day)); run --iphone; exits 0
  local later=$now; now=$((now + 6 * day + hour)); rm "$box"/profiles/*; issues $((now + 7 * day))
  touch "$box/install-fails"; run --iphone; exits 1; hasnt "Renewed"
  rm "$box/install-fails"; run --iphone; exits 0; has "Renewed:"; has "Before: Fri Jan 22, 2027 at 3:00 AM EST"
}
refuses() { exits 1; never "install iphone"; has "Nothing was installed"; hasnt "Renewed"; has "$1"; }
case_iphone_refuses_a_missing_profile() { run --iphone; refuses "has no signing profile"; }
case_iphone_refuses_a_malformed_profile() { print junk > "$box/profiles/x.mobileprovision"; run --iphone; refuses "can't be read"; }
case_iphone_refuses_an_expired_signature() { held $((now - hour)); run --iphone; refuses "already expired"; }
case_iphone_refuses_the_exact_cutoff() { held $now; run --iphone; refuses "already expired"; }
case_iphone_refuses_another_device() { issues $((now + 7 * day)) device=OTHER; run --iphone; refuses "doesn't include this iPhone"; }
case_iphone_refuses_another_team() { issues $((now + 7 * day)) team=OTHER12345; run --iphone; refuses "another team"; }
case_iphone_refuses_another_app_id() { issues $((now + 7 * day)) app=com.example.other; run --iphone; refuses "another app"; }
case_iphone_refuses_a_certificate_outside_the_profile() { issues $((now + 7 * day)) cert=$shared/other.der; run --iphone; refuses "certificate"; }
case_iphone_refuses_the_wrong_bundle() { issues $((now + 7 * day)); print com.example.wrong > "$box/xcode/bundle"; run --iphone; refuses "com.example.wrong"; }
case_iphone_refuses_a_broken_signature() { issues $((now + 7 * day)); touch "$box/bad-signature"; run --iphone; refuses "signature"; }
case_iphone_accepts_a_wildcard_profile() { issues $((now + 7 * day)) "app=*"; run --iphone; exits 0; called "install iphone"; }
case_iphone_installed_but_locked() {
  cached $((now - hour)); issues $((now + 7 * day)); print 'reason: Locked ("because the device was not, or could not be, unlocked")' > "$box/launch-error"
  run --iphone; exits 0; has "Installed"; has "Not opened yet: the iPhone is locked"; hasnt "Opened Moonlid"
}
case_iphone_installed_but_untrusted() {
  issues $((now + 7 * day)); print 'its profile has not been explicitly trusted by the user' > "$box/launch-error"
  run --iphone; exits 0; has "Not opened yet"; has "VPN & Device Management"
}
case_iphone_still_enforces_prerequisites() {
  cached $((now - hour)); issues $((now + 7 * day)); stub xcode-select 'exit 1'
  run --iphone; exits 1; never "build iphone"; has "MISS"
}
case_iphone_wakes_an_idle_connection() {
  issues $((now + 7 * day)); print disconnected > "$box/phone"; run --iphone; exits 0; called "wake iphone"; called "install iphone"
}
case_iphone_first_install_with_a_reused_profile() {
  held $((now + 2 * day)); issues $((now + 7 * day)); run --iphone
  exits 0; times "build iphone" 2; has "Moonlid opens until Fri Jan 22, 2027"; hasnt "Renewed"
}
case_check_reports_the_install_not_the_build() {
  cached $((now - hour)); issues $((now + 7 * day)); run --iphone; exits 0
  cached $((now - 3 * day)); run --check; exits 0; hasnt "STALE"; has "The iPhone app installed on Jan 15 opens until Fri Jan 22, 2027"
}
case_never_runs_security_cms() { # it imports the signer's certificate into the login keychain
  grep -v '^ *#' "$box/repo/scripts/install.sh" | grep -q 'security cms' && fail "the installer runs security cms"; return 0
}
case_iphone_needs_a_phone() {
  cached $((now - hour)); : > "$box/phone"; run --iphone; exits 1; never "build iphone"; has "0 iPhones"
}

# ---------- cases: --mac ----------
case_mac_ignores_a_stale_iphone_build() {
  cached $((now - 3 * day)); run --mac
  exits 0; called "build mac"; never "build iphone"; [[ -d $box/Applications/Moonlid.app ]] || fail "the Mac app wasn't installed"
}
case_mac_ignores_a_damaged_iphone_profile() {
  mkdir -p "$app"; print junk > "$app/embedded.mobileprovision"; run --mac; exits 0; called "build mac"
}

# ---------- runner ----------
if [[ ${1:-} == --case ]]; then # internal: one case in its own process
  shared=$3; make_box "$4"; "case_$2"; exit 0
fi
root=$(mktemp -d -t moonlid-install-test); trap 'rm -rf "$root"' EXIT
mkdir -p "$root/shared"; setup_shared "$root/shared"
typeset -a cases
if (( $# )); then cases=("$@"); else cases=($(sed -n 's/^case_\([a-z0-9_]*\)().*/\1/p' "$0")); fi
print -rl -- $cases | xargs -P "${JOBS:-6}" -I{} /bin/zsh -c \
  'if o=$(INSTALL_SH="$4" /bin/zsh "$1" --case "$2" "$3/shared" "$3/$2" 2>&1); then print -r -- "  ok    ${2//_/ }"; touch "$3/$2.ok"
   else print -r -- "  FAIL  ${2//_/ }"$'"'\n'"'"$o"; fi' _ "${0:A}" {} "$root" "$installer"
passed=("$root"/*.ok)
print -r -- ""; print -r -- "${#passed} of ${#cases} passed"
(( ${#passed} == ${#cases} ))

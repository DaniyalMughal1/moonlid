#!/bin/zsh
# Moonlid installer. Builds the Mac and iPhone apps from this checkout with
# your own Apple team, installs the Mac app in /Applications and the iPhone
# app on a connected iPhone.
#
#   scripts/install.sh --check            read-only: what's here, what's missing, what would change
#   scripts/install.sh                    the Mac app, then the iPhone app if one is connected
#   scripts/install.sh --mac              only the Mac app
#   scripts/install.sh --iphone [--device UDID]
#                                         only the iPhone app (cable, unlocked, Developer Mode on)
#   scripts/install.sh --uninstall        say what Moonlid left on this Mac, and offer to remove it
#
# Questions it would ask in a terminal can be answered up front, for example by
# a coding agent after the owner agrees in chat (without them, and without a
# terminal, it stops and prints the exact command to run next):
#   --write-env        save the signing team and bundle ID prefix it shows into .env
#   --team TEAMID      sign with this team when Xcode has more than one
#   --quit-running     quit a running Moonlid so the new build can replace it
#   --remove-app, --reset-permissions, --delete-cache   (for --uninstall)
#
# What it changes, and nothing else:
#   - writes DEVELOPMENT_TEAM and BUNDLE_ID_PREFIX into this checkout's .env
#     (gitignored), after asking;
#   - generates MeowDisplay.xcodeproj with XcodeGen (the project keeps its
#     upstream file name);
#   - builds into ~/Library/Caches/Moonlid/build;
#   - copies Moonlid.app into /Applications, replacing only a Moonlid.app
#     that has this checkout's bundle ID;
#   - installs the iPhone app over the one that's there and opens it, with
#     Xcode's devicectl, after checking how the new build is signed. If Xcode
#     signed it with a profile that ends soon, that one profile is moved from
#     Xcode's folder to ~/Library/Caches/Moonlid/replaced-profiles, so Xcode
#     asks Apple for a new one (and moved back if it doesn't get one).
# It never uses sudo, never installs other software (XcodeGen, BlackHole,
# Ollama, models) and never changes system settings. It prints how, and you
# decide. Run it again at any time: every step checks first, an up-to-date
# Mac app isn't replaced, and an interrupted run leaves nothing half-installed.
set -euo pipefail
emulate -L zsh

repo=${0:A:h:h}
cd "$repo"
cache=${MOONLID_CACHE:-$HOME/Library/Caches/Moonlid}
dd=$cache/build
config=${MOONLID_CONFIGURATION:-Release}
apps=${MOONLID_APPLICATIONS:-/Applications}   # overridable only to test the installer
app_name=Moonlid
[[ $config == Debug ]] && app_name="Moonlid Dev"
min_macos=14.0
min_ios=16.4
ios_app=$dd/Build/Products/$config-iphoneos/OpenSidecariOS.app
installs=$cache/iphone-installs.txt   # what this Mac last put on each iPhone, and when it stops opening
xcode_profiles=${MOONLID_XCODE_PROFILES:-$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles}   # overridable only to test the installer
renew_below=$(( 6 * 86400 ))   # a free team's profile lasts 7 days: with less than 6 left, ask for a new one

mode=install
team="" prefix="" found_team="" proposed_prefix="" phone_count=0 xcode_ok=0 built_app="" udid="" phone=""
want_mac=1 want_phone=1 device="" team_arg=""
typeset -a approved needs orig_args
orig_args=("$@")
while (( $# )); do
  case $1 in
    --check) mode=check ;;
    --uninstall) mode=uninstall ;;
    --mac) want_phone=0 ;;
    --iphone) want_mac=0 ;;
    --device) shift; device=${1:-} ;;
    --team) shift; team_arg=${1:-} ;;
    --write-env|--quit-running|--remove-app|--reset-permissions|--delete-cache) approved+=(${1#--}) ;;
    -h|--help) sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "Unknown option: $1 (see --help)"; exit 2 ;;
  esac
  shift
done
# Scratch files for detection live in a private temporary folder, so --check
# writes nothing anywhere.
scratch=$(mktemp -d -t moonlid-install)
trap 'rm -rf "$scratch"' EXIT
trap 'print -u2 ""; print -u2 "Interrupted. Nothing is half-installed: run the same command again to continue."; exit 130' INT TERM

# ---------- output helpers ----------
ok()   { print -r -- "  ok    $*"; }
miss() { print -r -- "  MISS  $*"; missing=$((missing + 1)); }
stale() { print -r -- "  STALE $*"; stale_count=$((stale_count + 1)); }   # worth fixing, never blocks a build
opt()  { print -r -- "  --    $*"; }
info() { print -r -- "        $*"; }
step() { print -r -- ""; print -r -- "==> $*"; }
die()  { print -u2 -r -- ""; print -u2 -r -- "error: $*"; exit 1; }
ask()  { # ask FLAG "question" -> 0 for yes. --FLAG answers it up front; never yes without it or a terminal.
  local flag=$1 question=$2
  if (( ${approved[(Ie)$flag]} )); then print -r -- "        $question yes (--$flag)"; return 0; fi
  if [[ ! -t 0 ]]; then
    print -r -- "        $question (no terminal to ask; --$flag answers yes)"
    needs+=($flag); return 1
  fi
  local reply; read -r "reply?        $question [y/N] "; [[ $reply == [yY]* ]]
}
next_command() { # the same command with the approvals it still needs
  local -a args=("${orig_args[@]}") f
  for f in $needs; do (( ${args[(Ie)--$f]} )) || args+=(--$f); done
  print -r -- "scripts/install.sh${args:+ ${(j: :)args}}"
}
stop_for_approval() { # stop_for_approval "what was left undone"
  print -u2 -r -- ""
  print -u2 -r -- "Stopped: $1"
  print -u2 -r -- "Next, if the owner agrees: $(next_command)"
  exit 3
}
mask() { local s=$1; (( ${#s} > 4 )) && print -r -- "******${s[-2,-1]}" || print -r -- "****"; }
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" == "$2" ]]; }
json_eval() { # json_eval FILE 'js expression over d' -> prints result
  /usr/bin/osascript -l JavaScript -e 'function run(a){const d=JSON.parse($.NSString.stringWithContentsOfFileEncodingError(a[0],4,null).js);return String(new Function("d","return ("+a[1]+")")(d))}' "$1" "$2"
}
env_get() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1 || true; }

# ---------- how the iPhone app is signed (read-only) ----------
now_s() { date +%s; }
when() { LC_ALL=C date -r "$1" '+%a %b %-d, %Y at %-I:%M %p %Z'; }   # this Mac's time zone
span() { # span SECONDS -> "5 hours"
  local n=$1
  if (( n < 3600 )); then print "less than an hour"
  elif (( n < 7200 )); then print "1 hour"
  elif (( n < 2 * 86400 )); then print "$(( n / 3600 )) hours"
  else print "$(( n / 86400 )) days"; fi
}
plist_get() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

# read_profile FILE -> profile_state (missing, unreadable or ok), profile_expires
# (seconds since 1970) and the decoded profile in $profile_plist. openssl rather
# than 'security cms', which adds the signer's certificate to your keychain.
profile_state=missing profile_expires=0 profile_plist=$scratch/profile.plist
read_profile() {
  local raw
  profile_state=missing profile_expires=0
  [[ -f $1 ]] || return 0
  profile_state=unreadable
  /usr/bin/openssl smime -verify -noverify -inform der -in "$1" > "$profile_plist" 2>/dev/null || return 0
  raw=$(plist_get "$profile_plist" ExpirationDate) || return 0
  raw=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$raw" +%s 2>/dev/null) || return 0
  profile_expires=$raw profile_state=ok
}

phone_key() { print -rn -- "$1" | shasum -a 256 | cut -c1-12; }
last_install() { # last_install UDID BUNDLE -> when the app last installed there from this Mac stops opening
  [[ -f $installs ]] || return 0
  awk -v k="$(phone_key "$1")" -v b="$2" '$1 == k && $2 == b && $3 ~ /^[0-9]+$/ { e = $3 } END { if (e) print e }' "$installs"
}
remember_install() { # remember_install UDID BUNDLE EXPIRES
  local key=$(phone_key "$1")
  { [[ ! -f $installs ]] || awk -v k="$key" -v b="$2" '!($1 == k && $2 == b)' "$installs"
    print -r -- "$key $2 $3 $(now_s)"; } > "$installs.new"
  mv "$installs.new" "$installs"
}

report_deadline() { # report_deadline "what" EXPIRES. Whole seconds: the deadline itself counts as expired.
  local left=$(( $2 - $(now_s) ))
  if (( left <= 0 )); then stale "$1 stopped opening on $(when $2) ($(span $(( -left ))) ago). Renew it: scripts/install.sh --iphone"
  elif (( left < 2 * 86400 )); then opt "$1 opens until $(when $2): $(span $left) left. Renew it now: scripts/install.sh --iphone"
  else ok "$1 opens until $(when $2): $(span $left) left. Renew it with scripts/install.sh --iphone"; fi
}
report_phone_app() {
  local line known=0
  if [[ -f $installs ]]; then
    for line in ${(f)"$(<$installs)"}; do
      local -a f=(${=line})
      [[ ${f[2]:-} == "${prefix:-none}.ios" && ${f[3]:-} == <-> && ${f[4]:-} == <-> ]] || continue
      known=1; report_deadline "The iPhone app installed on $(LC_ALL=C date -r ${f[4]} '+%b %-d')" ${f[3]}
    done
  fi
  (( known )) && return 0
  # No record: all this Mac can say is how its last build was signed.
  [[ -d $ios_app ]] || return 0
  read_profile "$ios_app/embedded.mobileprovision"
  case $profile_state in
    ok) report_deadline "The last iPhone app built here" $profile_expires ;;
    missing) opt "The last iPhone app built here has no signing profile, so there's no expiry to read. scripts/install.sh --iphone builds a new one" ;;
    unreadable) opt "The last iPhone app built here has a signing profile that can't be read, so its expiry is unknown. scripts/install.sh --iphone builds a new one" ;;
  esac
}

# ---------- detection (read-only) ----------
missing=0 stale_count=0
detect() {
  step "This Mac"
  local macos=$(sw_vers -productVersion)
  if version_ge "$macos" "$min_macos"; then ok "macOS $macos (Moonlid builds for $min_macos and later; tested on 27.0)"; else miss "macOS $macos is older than $min_macos"; fi
  [[ $(uname -m) == arm64 ]] && ok "Apple silicon" || miss "Intel Mac: Moonlid builds for Apple silicon only"
  local batt=$(pmset -g batt | head -1)
  [[ $batt == *"AC Power"* ]] && ok "On power" || opt "On battery. Moonlid's lid-closed availability runs on power by default"
  local cache_parent=$cache; while [[ ! -d $cache_parent ]]; do cache_parent=${cache_parent:h}; done
  local free_gb=$(df -g "$cache_parent" | awk 'NR==2{print $4}')
  if (( free_gb >= 10 )); then ok "$free_gb GB free (a build needs about 3 GB)"
  elif (( free_gb >= 4 )); then opt "Only $free_gb GB free. A build needs about 3 GB; Xcode's own caches need more"
  else miss "Only $free_gb GB free; a build needs about 3 GB. Free some space, then run this again"; fi
  if pmset -g | grep -qE '^ *SleepDisabled *1'; then
    opt "System sleep is turned OFF system-wide right now (SleepDisabled 1). If Moonlid didn't turn it off, another tool did; Moonlid leaves it alone"
  fi

  step "Build tools"
  local xdir=$(xcode-select -p 2>/dev/null || true)
  if [[ -z $xdir || $xdir == *CommandLineTools* ]]; then
    miss "Full Xcode is not selected (xcode-select -p: ${xdir:-none}). Install Xcode from the App Store, open it once, then: sudo xcode-select -s /Applications/Xcode.app"
    xcode_ok=0
  else
    xcode_ok=1
    ok "$(xcodebuild -version 2>/dev/null | head -1) at ${xdir%/Contents/Developer} (tested with Xcode 27.3)"
    xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || miss "Xcode hasn't finished its first launch. Open Xcode once and accept its license and components"
  fi
  if command -v xcodegen >/dev/null; then ok "XcodeGen $(xcodegen --version 2>/dev/null | sed 's/Version: //')"
  else miss "XcodeGen is not installed. It generates the Xcode project. Install it yourself, e.g. 'brew install xcodegen' (https://github.com/yonaskolb/XcodeGen)"; fi
  command -v git >/dev/null && ok "git" || miss "git"

  step "Signing"
  team=$(env_get DEVELOPMENT_TEAM); prefix=$(env_get BUNDLE_ID_PREFIX)
  teams_json=$scratch/xcode-teams.json
  if defaults export com.apple.dt.Xcode - 2>/dev/null | plutil -extract IDEProvisioningTeamByIdentifier json -o "$teams_json" - 2>/dev/null; then
    team_count=$(json_eval "$teams_json" 'Object.values(d).flat().length')
    local team_ids=$(json_eval "$teams_json" 'Object.values(d).flat().map(t=>t.teamID).join(" ")')
    if [[ -n $team_arg ]]; then
      if [[ " $team_ids " == *" $team_arg "* ]]; then found_team=$team_arg; ok "Team from --team: $(mask $team_arg)"
        [[ -n $team && $team != "$team_arg" ]] && info "  .env has another team ($(mask $team)); --write-env replaces it"
        team=""
      else miss "--team $(mask $team_arg) isn't one of the teams in Xcode (Xcode > Settings > Accounts)"; fi
    elif [[ -z $team && $team_count == 1 ]]; then
      found_team=$(json_eval "$teams_json" 'Object.values(d).flat()[0].teamID')
      local kind=$(json_eval "$teams_json" 'Object.values(d).flat()[0].teamType')
      ok "One Apple team in Xcode ($kind, $(mask $found_team))"
    elif [[ -n $team ]]; then
      ok "Team in .env: $(mask $team)"
    else
      miss "$team_count Apple teams in Xcode. Choose one: run again with --team TEAMID (Xcode > Settings > Accounts shows the IDs)"
    fi
  else
    if [[ -n $team ]]; then ok "Team in .env: $(mask $team)"
    else miss "No Apple account in Xcode. Open Xcode > Settings > Accounts, add your Apple ID (a free Personal Team works), then run this again"; fi
  fi
  if [[ -n $prefix ]]; then ok "Bundle ID prefix in .env: $prefix (apps: $prefix.mac, $prefix.ios)"
  else
    local seed=${team:-${found_team:-$USER}}
    proposed_prefix="local.moonlid.$(print -rn -- "$seed" | shasum -a 256 | cut -c1-8)"
    opt "No bundle ID prefix yet. Proposed: $proposed_prefix (unique to your team, so it never collides with another Moonlid or MeowDisplay)"
  fi

  step "Mac app"
  local dest=$apps/$app_name.app expected=${prefix:-$proposed_prefix}.mac
  [[ $config == Debug ]] && expected=$expected.debug
  if [[ -d $dest ]]; then
    local have=$(defaults read "$dest/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    if [[ $have == "$expected" ]]; then ok "$dest is installed (same bundle ID: will be replaced by the new build)"
    else miss "$dest exists with bundle ID '${have:-unknown}', not $expected. The installer won't overwrite another app. Move it away or set BUNDLE_ID_PREFIX to match"; fi
  else opt "$dest is not installed yet (will be added)"; fi

  step "iPhone"
  local devs=$scratch/devices.json
  phone_count=0
  if (( xcode_ok )) && xcrun devicectl list devices --json-output "$devs" >/dev/null 2>&1; then
    phone_list=$(json_eval "$devs" 'd.result.devices.filter(x=>x.hardwareProperties.reality=="physical"&&x.hardwareProperties.platform=="iOS").map(x=>[x.hardwareProperties.udid,x.deviceProperties.osVersionNumber,x.deviceProperties.developerModeStatus||"unknown",x.connectionProperties.tunnelState||"unknown",x.deviceProperties.name].join("|")).join("\n")')
    if [[ -z $phone_list ]]; then opt "No iPhone has been paired with this Mac yet. Connect it by cable, unlock it and tap Trust"
    else
      local line
      for line in ${(f)phone_list}; do
        local -a f=("${(@s:|:)line}")
        phone_count=$((phone_count + 1))
        local state="${f[4]}"
        local note="iOS ${f[2]}, Developer Mode ${f[3]}, connection $state"
        version_ge "${f[2]}" "$min_ios" || note="$note, TOO OLD (needs $min_ios+)"
        info "iPhone \"${f[5]}\" ($(mask ${f[1]})): $note"
        [[ ${f[3]} == enabled ]] || info "  Turn on Developer Mode: Settings > Privacy & Security > Developer Mode, restart, confirm"
        [[ $state == connected ]] || info "  Not reachable right now: plug in the cable and unlock the phone"
      done
    fi
  else opt "Can't list iPhones (needs full Xcode)"; fi
  report_phone_app

  step "Optional, for agents and voice (Moonlid works without them)"
  [[ -d /Applications/ChatGPT.app ]] && ok "ChatGPT app (for OpenAI's Skydive agent)" || opt "ChatGPT app not found (needed only for the Skydive agent)"
  if [[ -d /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver ]] || system_profiler SPAudioDataType 2>/dev/null | grep -q "BlackHole 2ch"; then ok "BlackHole 2ch (live speech from the iPhone into Skydive)"
  else opt "BlackHole 2ch not found (needed only to speak to Skydive from the iPhone; https://existential.audio/blackhole/ — install it yourself)"; fi
  if command -v ollama >/dev/null || [[ -d /Applications/Ollama.app ]]; then
    if curl -s -m 2 http://127.0.0.1:11434/api/version >/dev/null 2>&1; then ok "Ollama is running on this Mac (local models for Freefall)"
    else opt "Ollama is installed but not running"; fi
  else opt "Ollama not found (needed only for the local Freefall agent; https://ollama.com)"; fi
  local ff=${SKYDIVE_FREEFALL_BUNDLE:-$HOME/Library/Caches/SkydiveRemote/freefall-bundle}/Freefall
  [[ -x $ff/python/bin/python3 ]] && ok "Freefall runtime is built and will be bundled into the Mac app" || opt "Freefall runtime not built: the Mac app builds without it, and Freefall shows as unavailable (see scripts/bundle-freefall.sh)"
}

# ---------- actions ----------
write_env() {
  local new_team=${team:-${found_team:-}} new_prefix=${prefix:-$proposed_prefix}
  [[ -n $new_team ]] || die "No Apple team to sign with. Add your Apple ID in Xcode > Settings > Accounts (or set DEVELOPMENT_TEAM in .env)."
  if [[ $new_team != "$team" || $new_prefix != "$prefix" ]]; then
    step "Signing config"
    info "Will write to $repo/.env (gitignored, stays on this Mac):"
    info "  DEVELOPMENT_TEAM=$(mask $new_team)   BUNDLE_ID_PREFIX=$new_prefix"
    ask write-env "Write it?" || stop_for_approval "the signing values above weren't saved. Nothing was written."
    touch .env
    grep -v -E '^(DEVELOPMENT_TEAM|BUNDLE_ID_PREFIX)=' .env > .env.tmp || true
    { cat .env.tmp; print -r -- "DEVELOPMENT_TEAM=$new_team"; print -r -- "BUNDLE_ID_PREFIX=$new_prefix"; } > .env
    rm -f .env.tmp
    team=$new_team; prefix=$new_prefix
  fi
}

generate() {
  mkdir -p "$cache"
  step "Generating the Xcode project"
  ./generate.sh > "$cache/generate.log" 2>&1 || { tail -20 "$cache/generate.log"; die "XcodeGen failed (log: $cache/generate.log)"; }
  ok "MeowDisplay.xcodeproj"
}

build_mac() {
  step "Building $app_name for the Mac ($config, team $(mask $team)) — a few minutes the first time"
  local log=$cache/mac-build.log
  if ! xcodebuild -project MeowDisplay.xcodeproj -scheme OpenSidecarMac -configuration "$config" \
       -destination 'generic/platform=macOS' -derivedDataPath "$dd" -allowProvisioningUpdates \
       DEVELOPMENT_TEAM="$team" build > "$log" 2>&1; then
    grep -E "error:|requires a development team|No Account|provisioning" "$log" | head -10
    die "The Mac build failed (log: $log). If it's about signing: open MeowDisplay.xcodeproj in Xcode, select the OpenSidecarMac target > Signing & Capabilities, pick your team once, then run this again."
  fi
  built_app="$dd/Build/Products/$config/$app_name.app"
  [[ -d $built_app ]] || die "Build succeeded but $built_app is missing"
  codesign --verify --deep --strict "$built_app" || die "The built app's signature doesn't verify"
  ok "Built and verified $built_app"
}

install_mac() {
  local dest=$apps/$app_name.app expected
  expected=$(defaults read "$built_app/Contents/Info" CFBundleIdentifier)
  if [[ -d $dest ]]; then
    local have=$(defaults read "$dest/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    [[ $have == "$expected" ]] || die "$dest belongs to another app ($have). Not replacing it."
    if cmp -s "$built_app/Contents/MacOS/$app_name" "$dest/Contents/MacOS/$app_name" \
       && cmp -s "$built_app/Contents/Info.plist" "$dest/Contents/Info.plist"; then
      ok "$dest is already this build: left as it is (permissions and pairing unchanged)"
      pgrep -f "$dest/Contents/MacOS/" >/dev/null || open "$dest"
      return 0
    fi
    if pgrep -f "$dest/Contents/MacOS/" >/dev/null; then
      ask quit-running "$app_name is running. Quit it to replace it?" || stop_for_approval "$app_name is still running, so it wasn't replaced."
      osascript -e "tell application id \"$expected\" to quit" >/dev/null 2>&1 || true
      for _ in {1..20}; do pgrep -f "$dest/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
      pgrep -f "$dest/Contents/MacOS/" >/dev/null && die "$app_name didn't quit. Quit it from its menu bar icon and run this again."
    fi
  fi
  # Copy beside it first, so an interruption never leaves a half-copied app.
  rm -rf "$dest.installing"
  ditto "$built_app" "$dest.installing"
  rm -rf "$dest"
  mv "$dest.installing" "$dest"
  codesign --verify --deep --strict "$dest"
  ok "Installed $dest ($expected)"
  open "$dest"
  info "Opened. On first use macOS asks for Screen Recording and Accessibility (System Settings > Privacy & Security): you approve those yourself."
}

pick_phone() {
  local devs=$scratch/devices.json idle
  xcrun devicectl list devices --json-output "$devs" >/dev/null 2>&1 || die "Can't list devices (is full Xcode selected?)"
  # A phone that's plugged in but idle shows as disconnected until something talks to it.
  for idle in $(json_eval "$devs" 'd.result.devices.filter(x=>x.hardwareProperties.reality=="physical"&&x.hardwareProperties.platform=="iOS"&&x.connectionProperties.tunnelState=="disconnected").map(x=>x.hardwareProperties.udid).join(" ")'); do
    [[ -z $device || $device == "$idle" ]] || continue
    xcrun devicectl device info lockState --device "$idle" --timeout 20 >/dev/null 2>&1 || true
    xcrun devicectl list devices --json-output "$devs" >/dev/null 2>&1 || true
  done
  local list=$(json_eval "$devs" 'd.result.devices.filter(x=>x.hardwareProperties.reality=="physical"&&x.hardwareProperties.platform=="iOS"&&x.connectionProperties.tunnelState=="connected").map(x=>x.hardwareProperties.udid+"|"+x.deviceProperties.osVersionNumber+"|"+(x.deviceProperties.developerModeStatus||"unknown")).join("\n")')
  if [[ -n $device ]]; then
    phone=$(print -r -- "$list" | grep "^$device|" || true)
    [[ -n $phone ]] || die "That iPhone isn't connected. Plug it in, unlock it and run this again."
  else
    local n=$(print -r -- "$list" | grep -c . || true)
    (( n == 1 )) || die "$n iPhones are connected and unlocked. Plug in one (cable, unlocked, Trust), or pass --device UDID."
    phone=$list
  fi
  local -a f=("${(@s:|:)phone}")
  udid=${f[1]}
  version_ge "${f[2]}" "$min_ios" || die "This iPhone runs iOS ${f[2]}; Moonlid needs $min_ios or later."
  [[ ${f[3]} == enabled ]] || die "Developer Mode is off on this iPhone. Settings > Privacy & Security > Developer Mode, turn it on, restart, confirm, then run this again. (If the switch isn't there yet, open Xcode > Window > Devices and Simulators with the phone connected once.)"
}

build_phone() {
  xcodebuild -project MeowDisplay.xcodeproj -scheme OpenSidecariOS -configuration "$config" \
    -destination "id=$udid" -derivedDataPath "$dd" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    DEVELOPMENT_TEAM="$team" build > "$cache/ios-build.log" 2>&1
}

# Everything iOS will check, checked here first. 0 when $ios_app can go on this
# iPhone ($profile_expires is its deadline); otherwise 1, with the reason in $why.
check_phone_app() {
  local bid full lead pattern signed cert ends i n
  why=""
  [[ -d $ios_app ]] || { why="The built app is missing."; return 1; }
  bid=$(plist_get "$ios_app/Info.plist" CFBundleIdentifier) || bid=missing
  [[ $bid == "$prefix.ios" ]] || { why="Its bundle ID is $bid, not $prefix.ios."; return 1; }
  codesign --verify --deep --strict "$ios_app" 2>/dev/null || { why="Its signature doesn't verify."; return 1; }
  [[ $(codesign -dvv "$ios_app" 2>&1 | sed -n 's/^TeamIdentifier=//p') == "$team" ]] || { why="It's signed by another team, not $(mask $team)."; return 1; }

  read_profile "$ios_app/embedded.mobileprovision"
  case $profile_state in
    missing) why="It has no signing profile, so iOS would refuse it."; return 1 ;;
    unreadable) why="Its signing profile can't be read, so its expiry can't be checked."; return 1 ;;
  esac
  [[ $(plist_get "$profile_plist" TeamIdentifier.0) == "$team" ]] || { why="Its profile belongs to another team, not $(mask $team)."; return 1; }
  full=$(plist_get "$profile_plist" Entitlements.application-identifier) || full=""
  lead=$(plist_get "$profile_plist" ApplicationIdentifierPrefix.0) || lead=$team
  pattern=${full#$lead.}   # the bundle ID, or a wildcard such as com.example.*
  [[ $bid == ${~pattern} ]] || { why="Its profile is for another app ($pattern)."; return 1; }
  codesign -d --entitlements - --xml "$ios_app" > "$scratch/entitlements.plist" 2>/dev/null || true
  signed=$(plist_get "$scratch/entitlements.plist" application-identifier) || signed=""
  [[ $signed == "$lead.$bid" ]] || { why="Its signed entitlements don't match its profile."; return 1; }
  [[ $(plist_get "$profile_plist" ProvisionsAllDevices) == true ]] \
    || plutil -extract ProvisionedDevices xml1 -o - "$profile_plist" 2>/dev/null | grep -qF "<string>$udid</string>" \
    || { why="Its profile doesn't include this iPhone ($(mask $udid))."; return 1; }

  # The certificate that signed it has to be one the profile names, and still valid.
  rm -f "$scratch"/signer*(N)
  codesign -d --extract-certificates="$scratch/signer" "$ios_app" 2>/dev/null || true
  [[ -f $scratch/signer0 ]] || { why="Its signing certificate can't be read."; return 1; }
  cert=$(base64 -i "$scratch/signer0" | tr -d '\n') n=$(plist_get "$profile_plist" DeveloperCertificates) || n=0
  for (( i = 0; i < n; i++ )); do
    [[ $(plist_get "$profile_plist" DeveloperCertificates.$i | tr -d '\n') == "$cert" ]] && break
  done
  (( i < n )) || { why="Its signing certificate isn't in its profile."; return 1; }
  ends=$(/usr/bin/openssl x509 -inform der -in "$scratch/signer0" -noout -enddate | sed 's/^notAfter=//')
  ends=$(LC_ALL=C date -j -u -f '%b %e %H:%M:%S %Y GMT' "$ends" +%s 2>/dev/null) || ends=0
  (( ends > $(now_s) )) || { why="Its signing certificate has expired."; return 1; }
  (( profile_expires > $(now_s) )) || { why="Xcode signed it with a profile that already expired ($(when $profile_expires))."; return 1; }
}

# Xcode keeps signing with the profile it has until that profile expires, so a
# rebuild alone can leave the deadline where it was. This sets aside the one
# profile for this app and team, and builds again so Xcode asks Apple for a new
# one. 0 if the deadline moved; otherwise the first build and the profile are back.
fresh_profile() {
  local old=$profile_expires bid=$prefix.ios p kept=$cache/replaced-profiles
  local -a mine
  for p in "$xcode_profiles"/*.mobileprovision(N); do
    read_profile "$p"
    [[ $profile_state == ok && $(plist_get "$profile_plist" IsXcodeManaged) == true \
       && $(plist_get "$profile_plist" TeamIdentifier.0) == "$team" \
       && $(plist_get "$profile_plist" Entitlements.application-identifier) == *".$bid" ]] && mine+=("$p")
  done
  profile_expires=$old
  (( ${#mine} )) || return 1
  info "Xcode reused a profile that ends on $(when $old). Asking for a new one (builds again)."
  ditto "$ios_app" "$scratch/first-build.app"
  mkdir -p "$kept"
  for p in $mine; do mv -f "$p" "$kept/"; done
  if build_phone && check_phone_app && (( profile_expires > old )); then return 0; fi
  for p in $mine; do [[ -e $p ]] || cp -p "$kept/${p:t}" "$p"; done
  rm -rf "$ios_app"; ditto "$scratch/first-build.app" "$ios_app"
  check_phone_app || die "The iPhone app can't be installed. $why Nothing was installed. Run scripts/install.sh --iphone again."
  return 1
}

install_phone() {
  pick_phone
  local bid=$prefix.ios before after launch=$cache/ios-launch.log
  before=$(last_install "$udid" "$bid")
  if [[ -z $before ]]; then   # nothing on record: the last build here is the best guess at what the phone has
    read_profile "$ios_app/embedded.mobileprovision"
    [[ $profile_state == ok ]] && before=$profile_expires
  fi
  step "Building Moonlid for the iPhone ($(mask $udid), $config) — the first build registers the phone with your team"
  if ! build_phone; then
    grep -E "error:|provisioning|App ID|maximum" "$cache/ios-build.log" | head -10
    die "The iPhone build failed (log: $cache/ios-build.log). Common fixes: open MeowDisplay.xcodeproj in Xcode, select OpenSidecariOS > Signing & Capabilities and pick your team; a free Personal Team can register at most 10 app IDs a week."
  fi
  check_phone_app || die "The iPhone app was built, but it can't be installed. $why Nothing was installed. Next: open Xcode > Settings > Accounts and check your Apple ID is signed in, then MeowDisplay.xcodeproj > OpenSidecariOS > Signing & Capabilities (Automatically manage signing on, your team picked), and run scripts/install.sh --iphone again."
  if (( profile_expires - $(now_s) < renew_below )); then fresh_profile || true; fi
  after=$profile_expires
  ok "Built, signed for this iPhone, and checked"

  step "Installing on the iPhone, over the app that's there (keep it unlocked)"
  xcrun devicectl device install app --device "$udid" "$ios_app" > "$cache/ios-install.log" 2>&1 || { tail -5 "$cache/ios-install.log"; die "Install failed (log: $cache/ios-install.log). The app already on the phone wasn't changed. Connect the cable, unlock the phone and run scripts/install.sh --iphone again."; }
  ok "Installed"
  remember_install "$udid" "$bid" "$after"
  if [[ -n $before ]] && (( after > before )); then
    ok "Renewed: Moonlid now opens until $(when $after) ($(span $(( after - $(now_s) ))) left)"
    info "Before: $(when $before)"
  elif (( after - $(now_s) >= renew_below )); then
    if [[ -n $before ]]; then ok "Same deadline as before: $(when $after) ($(span $(( after - $(now_s) ))) left). It didn't need renewing yet"
    else ok "Moonlid opens until $(when $after) ($(span $(( after - $(now_s) ))) left)"; fi
  else
    opt "Not renewed: Moonlid still opens only until $(when $after) ($(span $(( after - $(now_s) ))) left)"
    info "Xcode didn't get a new signing profile. Open Xcode > Settings > Accounts, sign in to your Apple ID again if it"
    info "asks, and run scripts/install.sh --iphone again. If the date still doesn't move, run it right after $(when $after)."
  fi

  if xcrun devicectl device process launch --device "$udid" "$bid" > "$launch" 2>&1; then ok "Opened Moonlid on the iPhone"
  elif grep -qiE 'locked|not be, unlocked' "$launch"; then
    opt "Not opened yet: the iPhone is locked. Unlock it and tap Moonlid, to check it and to update its reminders"
  elif grep -qiE 'explicitly trusted|invalid code signature' "$launch"; then
    opt "Not opened yet: iOS doesn't trust your developer profile yet"
    info "On the iPhone: Settings > General > VPN & Device Management > your Apple ID > Trust, then open Moonlid."
  else opt "Not opened yet (log: $launch). Tap Moonlid on the iPhone to check it"; fi
  if [[ -n $before ]]; then info "Pairing and settings on the iPhone carry over."
  else info "Allow Local Network when asked. Then on the Mac, Moonlid shows a pairing code: check it matches the phone's before you accept."; fi
  info "A free Personal Team's profile ends seven days after Apple issues it, whenever you install. Renew with scripts/install.sh --iphone from this folder."
}

uninstall() {
  step "What Moonlid left on this Mac"
  local prefix=$(env_get BUNDLE_ID_PREFIX)
  local -a found=("$apps/Moonlid.app" "$apps/Moonlid Dev.app")
  local a
  for a in $found; do
    [[ -d $a ]] || continue
    local id=$(defaults read "$a/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    info "$a ($id)"
    if [[ -n $prefix && $id != $prefix.* ]]; then info "  not built from this checkout's prefix ($prefix): left alone"; continue; fi
    if ask remove-app "Quit and move $a to the Trash?"; then
      osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true; sleep 1
      osascript -e "tell application \"Finder\" to delete POSIX file \"$a\"" >/dev/null && ok "Moved to the Trash"
      if ask reset-permissions "Also reset the permissions macOS granted it (Screen Recording, Accessibility, Microphone)?"; then tccutil reset All "$id" >/dev/null 2>&1 && ok "Permissions reset for $id"; fi
    fi
  done
  if pmset -g | grep -qE '^ *SleepDisabled *1'; then
    info "System sleep is still turned off (SleepDisabled 1). Before you remove Moonlid, use its Turn Sleep Back On,"
    info "or run this yourself in Terminal:  sudo pmset -a disablesleep 0"
  fi
  [[ -d $cache ]] && ask delete-cache "Delete the build cache $cache?" && rm -rf "$cache" && ok "Build cache deleted"
  info "On the iPhone: touch and hold Moonlid > Remove App."
  info "Pairing keys for removed devices live in each app's keychain items and go with the apps."
}

# ---------- main ----------
case $mode in
  check)
    detect
    step "Summary"
    if (( missing )); then print -r -- "  $missing thing(s) to fix before installing (MISS above). Nothing was changed."
      print -r -- "  Next: fix the first MISS, then run scripts/install.sh --check again."; exit 1; fi
    print -r -- "  Ready. 'scripts/install.sh' would: write .env if needed, generate the Xcode project, build $app_name,"
    print -r -- "  install it in /Applications and open it, then build and install the iPhone app on a connected iPhone."
    print -r -- "  Nothing was changed."
    (( stale_count )) && print -r -- "  The iPhone app has expired (STALE above). That blocks nothing: connect the iPhone and renew it."
    if [[ -z $team || -z $prefix ]]; then
      print -r -- "  Next: scripts/install.sh --write-env   (saves the signing team and prefix shown above to .env; ask the owner first)"
    elif (( stale_count )); then
      print -r -- "  Next: scripts/install.sh --iphone"
    else
      print -r -- "  Next: scripts/install.sh"
    fi
    ;;
  uninstall) uninstall ;;
  install)
    detect
    (( missing == 0 )) || die "Fix the MISS items above first (nothing was changed)."
    write_env
    generate
    if (( want_mac )); then build_mac; install_mac; fi
    if (( want_phone )); then
      if (( phone_count == 0 )) && (( want_mac )); then
        step "iPhone"; info "No iPhone connected. When it is (cable, unlocked, Trust, Developer Mode on): scripts/install.sh --iphone"
      else install_phone; fi
    fi
    step "Done"
    info "To interrupt Skydive, use Stop on Screen in the iPhone's tray. Uninstall: scripts/install.sh --uninstall"
    ;;
esac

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
# What it changes, and nothing else:
#   - writes DEVELOPMENT_TEAM and BUNDLE_ID_PREFIX into this checkout's .env
#     (gitignored), after asking;
#   - generates MeowDisplay.xcodeproj with XcodeGen (the project keeps its
#     upstream file name);
#   - builds into ~/Library/Caches/Moonlid/build;
#   - copies Moonlid.app into /Applications, replacing only a Moonlid.app
#     that has this checkout's bundle ID;
#   - installs and opens the iPhone app with Xcode's devicectl.
# It never uses sudo, never installs other software (XcodeGen, BlackHole,
# Ollama, models) and never changes system settings. It prints how, and you
# decide. Run it again at any time: every step checks first.
set -euo pipefail
emulate -L zsh

repo=${0:A:h:h}
cd "$repo"
cache=${MOONLID_CACHE:-$HOME/Library/Caches/Moonlid}
dd=$cache/build
config=${MOONLID_CONFIGURATION:-Release}
app_name=Moonlid
[[ $config == Debug ]] && app_name="Moonlid Dev"
min_macos=14.0
min_ios=16.4

mode=install
team="" prefix="" found_team="" proposed_prefix="" phone_count=0 xcode_ok=0 built_app="" udid="" phone=""
want_mac=1 want_phone=1 device=""
while (( $# )); do
  case $1 in
    --check) mode=check ;;
    --uninstall) mode=uninstall ;;
    --mac) want_phone=0 ;;
    --iphone) want_mac=0 ;;
    --device) shift; device=${1:-} ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "Unknown option: $1 (see --help)"; exit 2 ;;
  esac
  shift
done

# ---------- output helpers ----------
ok()   { print -r -- "  ok    $*"; }
miss() { print -r -- "  MISS  $*"; missing=$((missing + 1)); }
opt()  { print -r -- "  --    $*"; }
info() { print -r -- "        $*"; }
step() { print -r -- ""; print -r -- "==> $*"; }
die()  { print -u2 -r -- ""; print -u2 -r -- "error: $*"; exit 1; }
ask()  { # ask "question" -> 0 for yes. Never assumes yes without a terminal.
  [[ -t 0 ]] || { print -r -- "        (no terminal to ask: skipped) $1"; return 1; }
  local reply; read -r "reply?        $1 [y/N] "; [[ $reply == [yY]* ]]
}
mask() { local s=$1; (( ${#s} > 4 )) && print -r -- "******${s[-2,-1]}" || print -r -- "****"; }
version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" == "$2" ]]; }
json_eval() { # json_eval FILE 'js expression over d' -> prints result
  /usr/bin/osascript -l JavaScript -e 'function run(a){const d=JSON.parse($.NSString.stringWithContentsOfFileEncodingError(a[0],4,null).js);return String(new Function("d","return ("+a[1]+")")(d))}' "$1" "$2"
}
env_get() { [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1 || true; }

# ---------- detection (read-only) ----------
missing=0
detect() {
  step "This Mac"
  local macos=$(sw_vers -productVersion)
  if version_ge "$macos" "$min_macos"; then ok "macOS $macos (Moonlid builds for $min_macos and later; tested on 27.0)"; else miss "macOS $macos is older than $min_macos"; fi
  [[ $(uname -m) == arm64 ]] && ok "Apple silicon" || opt "Intel Mac: the apps may build, but Moonlid is only tested on Apple silicon, and Freefall's bundled runtime is Apple silicon only"
  local batt=$(pmset -g batt | head -1)
  [[ $batt == *"AC Power"* ]] && ok "On power" || opt "On battery. Moonlid's lid-closed availability runs on power by default"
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
  teams_json=$cache/xcode-teams.json
  mkdir -p "$cache"
  if defaults export com.apple.dt.Xcode - 2>/dev/null | plutil -extract IDEProvisioningTeamByIdentifier json -o "$teams_json" - 2>/dev/null; then
    team_count=$(json_eval "$teams_json" 'Object.values(d).flat().length')
    if [[ -z $team && $team_count == 1 ]]; then
      found_team=$(json_eval "$teams_json" 'Object.values(d).flat()[0].teamID')
      local kind=$(json_eval "$teams_json" 'Object.values(d).flat()[0].teamType')
      ok "One Apple team in Xcode ($kind, $(mask $found_team))"
    elif [[ -n $team ]]; then
      ok "Team in .env: $(mask $team)"
    else
      miss "$team_count Apple teams in Xcode. Put the one to sign with in .env as DEVELOPMENT_TEAM=... (Xcode > Settings > Accounts shows the IDs)"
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
  local dest=/Applications/$app_name.app expected=${prefix:-$proposed_prefix}.mac
  [[ $config == Debug ]] && expected=$expected.debug
  if [[ -d $dest ]]; then
    local have=$(defaults read "$dest/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    if [[ $have == "$expected" ]]; then ok "$dest is installed (same bundle ID: will be replaced by the new build)"
    else miss "$dest exists with bundle ID '${have:-unknown}', not $expected. The installer won't overwrite another app. Move it away or set BUNDLE_ID_PREFIX to match"; fi
  else opt "$dest is not installed yet (will be added)"; fi

  step "iPhone"
  local devs=$cache/devices.json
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
    ask "Write it?" || die "Stopped. Nothing was written."
    touch .env
    grep -v -E '^(DEVELOPMENT_TEAM|BUNDLE_ID_PREFIX)=' .env > .env.tmp || true
    { cat .env.tmp; print -r -- "DEVELOPMENT_TEAM=$new_team"; print -r -- "BUNDLE_ID_PREFIX=$new_prefix"; } > .env
    rm -f .env.tmp
    team=$new_team; prefix=$new_prefix
  fi
}

generate() {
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
  local dest=/Applications/$app_name.app expected
  expected=$(defaults read "$built_app/Contents/Info" CFBundleIdentifier)
  if [[ -d $dest ]]; then
    local have=$(defaults read "$dest/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    [[ $have == "$expected" ]] || die "$dest belongs to another app ($have). Not replacing it."
    if pgrep -f "$dest/Contents/MacOS/" >/dev/null; then
      ask "$app_name is running. Quit it to replace it?" || die "Stopped. $app_name is still running."
      osascript -e "tell application id \"$expected\" to quit" >/dev/null 2>&1 || true
      for _ in {1..20}; do pgrep -f "$dest/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
      pgrep -f "$dest/Contents/MacOS/" >/dev/null && die "$app_name didn't quit. Quit it from its menu bar icon and run this again."
    fi
    rm -rf "$dest"
  fi
  ditto "$built_app" "$dest"
  codesign --verify --deep --strict "$dest"
  ok "Installed $dest ($expected)"
  open "$dest"
  info "Opened. On first use macOS asks for Screen Recording and Accessibility (System Settings > Privacy & Security): you approve those yourself."
}

pick_phone() {
  local devs=$cache/devices.json
  xcrun devicectl list devices --json-output "$devs" >/dev/null 2>&1 || die "Can't list devices (is full Xcode selected?)"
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

install_phone() {
  pick_phone
  step "Building Moonlid for the iPhone ($(mask $udid), $config) — the first build registers the phone with your team"
  local log=$cache/ios-build.log
  if ! xcodebuild -project MeowDisplay.xcodeproj -scheme OpenSidecariOS -configuration "$config" \
       -destination "id=$udid" -derivedDataPath "$dd" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
       DEVELOPMENT_TEAM="$team" build > "$log" 2>&1; then
    grep -E "error:|provisioning|App ID|maximum" "$log" | head -10
    die "The iPhone build failed (log: $log). Common fixes: open MeowDisplay.xcodeproj in Xcode, select OpenSidecariOS > Signing & Capabilities and pick your team; a free Personal Team can register at most 10 app IDs a week."
  fi
  local ios_app="$dd/Build/Products/$config-iphoneos/OpenSidecariOS.app"
  [[ -d $ios_app ]] || ios_app=$(print -r -- "$dd"/Build/Products/"$config"-iphoneos/*.app(N[1]))
  [[ -d $ios_app ]] || die "The built iPhone app is missing"
  step "Installing on the iPhone (keep it unlocked)"
  xcrun devicectl device install app --device "$udid" "$ios_app" > "$cache/ios-install.log" 2>&1 || { tail -5 "$cache/ios-install.log"; die "Install failed (log: $cache/ios-install.log)"; }
  ok "Installed"
  local bid=$(defaults read "$ios_app/Info" CFBundleIdentifier)
  if xcrun devicectl device process launch --device "$udid" "$bid" > "$cache/ios-launch.log" 2>&1; then ok "Opened Moonlid on the iPhone"
  else
    info "Couldn't open it automatically (the phone may be locked, or it doesn't trust your developer profile yet)."
    info "On the iPhone: Settings > General > VPN & Device Management > your Apple ID > Trust, then open Moonlid."
  fi
  info "Allow Local Network when asked. Then on the Mac, Moonlid shows a pairing code: check it matches the phone's before you accept."
  info "A free Personal Team's install stops opening after 7 days: run 'scripts/install.sh --iphone' again to refresh it."
}

uninstall() {
  step "What Moonlid left on this Mac"
  local prefix=$(env_get BUNDLE_ID_PREFIX)
  local -a apps=(/Applications/Moonlid.app "/Applications/Moonlid Dev.app")
  local a
  for a in $apps; do
    [[ -d $a ]] || continue
    local id=$(defaults read "$a/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
    info "$a ($id)"
    if [[ -n $prefix && $id != $prefix.* ]]; then info "  not built from this checkout's prefix ($prefix): left alone"; continue; fi
    if ask "Quit and move $a to the Trash?"; then
      osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true; sleep 1
      osascript -e "tell application \"Finder\" to delete POSIX file \"$a\"" >/dev/null && ok "Moved to the Trash"
      if ask "Also reset the permissions macOS granted it (Screen Recording, Accessibility, Microphone)?"; then tccutil reset All "$id" >/dev/null 2>&1 && ok "Permissions reset for $id"; fi
    fi
  done
  if pmset -g | grep -qE '^ *SleepDisabled *1'; then
    info "System sleep is still turned off (SleepDisabled 1). Before you remove Moonlid, use its Turn Sleep Back On,"
    info "or run this yourself in Terminal:  sudo pmset -a disablesleep 0"
  fi
  [[ -d $cache ]] && ask "Delete the build cache $cache?" && rm -rf "$cache" && ok "Build cache deleted"
  info "On the iPhone: touch and hold Moonlid > Remove App."
  info "Pairing keys for removed devices live in each app's keychain items and go with the apps."
}

# ---------- main ----------
case $mode in
  check)
    detect
    step "Summary"
    if (( missing )); then print -r -- "  $missing thing(s) to fix before installing (MISS above). Nothing was changed."; exit 1; fi
    print -r -- "  Ready. 'scripts/install.sh' would: write .env if needed, generate the Xcode project, build $app_name,"
    print -r -- "  install it in /Applications and open it, then build and install the iPhone app on a connected iPhone."
    print -r -- "  Nothing was changed."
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
    info "Stop an agent from the phone's Stop button or the Mac's menu bar. Uninstall: scripts/install.sh --uninstall"
    ;;
esac

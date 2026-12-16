# Shared helpers for scripts/release/*.sh. Sourced, never run. bash 3.2 (macOS's /bin/bash).
#
# Nothing here signs, uploads or changes the system. It reads the checkout, the
# gitignored .env and the tools Xcode installs.

# ---------- output ----------
step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '  ok    %s\n' "$*"; }
note() { printf '        %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*" >&2; }
die()  { printf '\nerror: %s\n' "$*" >&2; exit 1; }

# Team IDs, device IDs and the like are shown as ******XY, never in full.
mask() { local s="${1:-}"; if [ "${#s}" -gt 4 ]; then printf '******%s' "${s: -2}"; else printf '****'; fi; }

# Replace the home folder with ~ in anything that may end up in a shared file.
scrub_home() { sed -e "s#${HOME}#~#g"; }

# In place, for build logs kept as evidence: the home folder becomes ~, the
# team ID is masked, and certificate names (which carry the owner's name or
# email) become <name> with a masked certificate ID.
mask_log() {
  [ -f "$1" ] || return 0
  local args=(-e "s#${HOME}/#~/#g" -e "s#${HOME}\$#~#g"
    -e 's/((Apple Development|Apple Distribution|Developer ID Application|Developer ID Installer|iPhone Developer|iPhone Distribution|Mac Developer|3rd Party Mac Developer Application): )[^"(]*\(([A-Z0-9]{8})([A-Z0-9]{2})\)/\1<name> (******\4)/g'
    -e 's/((Apple|Developer|iPhone|Mac|3rd)[A-Za-z\\ ]*):\\ [^(]*\\\(([A-Z0-9]{8})([A-Z0-9]{2})\\\)/\1:\\ <name>\\ \\(******\4\\)/g'
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<email>/g')
  if [ -n "${DEVELOPMENT_TEAM:-}" ]; then args+=(-e "s/${DEVELOPMENT_TEAM}/$(mask "$DEVELOPMENT_TEAM")/g"); fi
  LC_ALL=C sed -E -i '' "${args[@]}" "$1"
}

need_tool() { command -v "$1" >/dev/null 2>&1 || die "$1 is missing. $2"; }

# ---------- the checkout ----------
# RELEASE_REPO: the checkout these scripts live in (not the caller's directory).
release_repo() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  git -C "$here" rev-parse --show-toplevel 2>/dev/null || die "not inside a git checkout: $here"
}

# Reads DEVELOPMENT_TEAM and BUNDLE_ID_PREFIX from .env without executing it.
load_env() {
  local repo="$1" line key val
  DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}"
  BUNDLE_ID_PREFIX="${BUNDLE_ID_PREFIX:-}"
  if [ -f "$repo/.env" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|\#*) continue ;; esac
      key="${line%%=*}"; val="${line#*=}"
      val="${val%\"}"; val="${val#\"}"
      case "$key" in
        DEVELOPMENT_TEAM) [ -n "$DEVELOPMENT_TEAM" ] || DEVELOPMENT_TEAM="$val" ;;
        BUNDLE_ID_PREFIX) [ -n "$BUNDLE_ID_PREFIX" ] || BUNDLE_ID_PREFIX="$val" ;;
      esac
    done < "$repo/.env"
  fi
  [ -n "$BUNDLE_ID_PREFIX" ] || die "BUNDLE_ID_PREFIX is not set. Run scripts/install.sh once (it writes .env), or add BUNDLE_ID_PREFIX=com.yourname.moonlid to .env."
  [ -n "$DEVELOPMENT_TEAM" ] || die "DEVELOPMENT_TEAM is not set. Run scripts/install.sh once, or add DEVELOPMENT_TEAM=<your team ID> to .env."
  case "$DEVELOPMENT_TEAM" in *[!A-Z0-9]*) die "DEVELOPMENT_TEAM in .env doesn't look like a team ID" ;; esac
  export DEVELOPMENT_TEAM BUNDLE_ID_PREFIX
}

# For commit $2 (default HEAD) sets COMMIT, COMMIT_SHORT, COMMIT_EPOCH, TAG
# (exact tag or empty), DIRTY (0/1, the working tree), SOURCE_URL (https, no
# credentials) and PUBLISHED (0/1: the commit is on a remote-tracking branch, a
# local proxy for "pushed"; no network used).
repo_facts() {
  local repo="$1" rev="${2:-HEAD}" remote
  COMMIT="$(git -C "$repo" rev-parse "$rev^{commit}")"
  COMMIT_SHORT="$(git -C "$repo" rev-parse --short=12 "$COMMIT")"
  COMMIT_EPOCH="$(git -C "$repo" log -1 --format=%ct "$COMMIT")"
  TAG="$(git -C "$repo" describe --tags --exact-match "$COMMIT" 2>/dev/null || true)"
  if [ -n "$(git -C "$repo" status --porcelain --untracked-files=no)" ]; then DIRTY=1; else DIRTY=0; fi
  remote="$(git -C "$repo" remote get-url origin 2>/dev/null || true)"
  case "$remote" in
    git@github.com:*) remote="https://github.com/${remote#git@github.com:}" ;;
    https://*@*) remote="https://${remote#https://*@}" ;;
  esac
  SOURCE_URL="${remote%.git}"
  [ -n "$SOURCE_URL" ] || SOURCE_URL="(no origin remote configured)"
  if [ -n "$(git -C "$repo" branch -r --contains "$COMMIT" 2>/dev/null)" ]; then PUBLISHED=1; else PUBLISHED=0; fi
}

# MARKETING_VERSION from version.txt at commit $3 (default HEAD), or $2 when
# given, checked against the format App Store Connect accepts for
# CFBundleShortVersionString.
resolve_version() {
  local repo="$1" override="${2:-}" rev="${3:-HEAD}" v
  if [ -n "$override" ]; then v="$override"; else v="$(git -C "$repo" show "$rev:version.txt" | tr -d ' \t\r\n')"; fi
  printf '%s' "$v" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$' \
    || die "version '$v' isn't one to three dot-separated integers (CFBundleShortVersionString). Fix version.txt or pass --version."
  MARKETING_VERSION="$v"
}

# CURRENT_PROJECT_VERSION: the number of commits up to commit $3 (default HEAD)
# unless overridden. Monotonic on one linear branch, so TestFlight builds of
# later commits sort later.
resolve_build_number() {
  local repo="$1" override="${2:-}" rev="${3:-HEAD}"
  if [ -n "$override" ]; then BUILD_NUMBER="$override"; else BUILD_NUMBER="$(git -C "$repo" rev-list --count "$rev")"; fi
  printf '%s' "$BUILD_NUMBER" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$' || die "build number '$BUILD_NUMBER' isn't one to three dot-separated integers"
}

# Exports exactly the committed tree of $COMMIT (from repo_facts; HEAD if
# unset), so no uncommitted edits or untracked files, into $2, adds the
# gitignored .env, and generates the project.
export_source() {
  local repo="$1" dest="$2" log="$3"
  rm -rf "$dest"
  mkdir -p "$dest"
  git -C "$repo" archive --format=tar "${COMMIT:-HEAD}" | tar -x -f - -C "$dest"
  if [ -f "$repo/.env" ]; then cp "$repo/.env" "$dest/.env"; chmod 600 "$dest/.env"; fi
  ( cd "$dest" && ./generate.sh ) > "$log" 2>&1 || { mask_log "$log"; tail -20 "$log" >&2; die "XcodeGen failed (log: $log)"; }
  mask_log "$log"
}

# Free space on the volume holding $1, in whole GB.
free_gb() { df -g "$1" | awk 'NR==2 { print $4 }'; }

# taskpolicy -b: run long builds at background priority (other builds share this Mac).
bg() { if [ "${RELEASE_BACKGROUND:-1}" = 1 ] && command -v taskpolicy >/dev/null 2>&1; then taskpolicy -b "$@"; else "$@"; fi; }

# Compiler flags that keep the builder's home folder out of the binaries
# (C/C++ __FILE__ in assertions, debug info): /Users/<name>/... becomes ~/...
prefix_map_settings() {
  printf '%s\n' \
    "OTHER_CFLAGS=\$(inherited) -ffile-prefix-map=${HOME}/=~/" \
    "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map ${HOME}/=~/"
}

xcode_facts() {
  XCODE_VERSION="$(xcodebuild -version 2>/dev/null | awk 'NR==1 { print $2 }')"
  XCODE_BUILD="$(xcodebuild -version 2>/dev/null | awk 'NR==2 { print $3 }')"
}

# The code-signing identities in the keychain, one name per line (no hashes).
signing_identities() { security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^ *[0-9][0-9]*) [0-9A-F]\{40\} "\(.*\)"$/\1/p'; }

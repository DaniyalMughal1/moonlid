#!/bin/sh
# Skydive Remote: Xcode build step for the Mac app. Copies the Freefall runtime
# built by scripts/bundle-freefall.sh into Contents/Resources/Freefall and
# signs its code with this build's identity, before Xcode signs the app.
#
# Signing follows Freefall's own packager (scripts/dmg_brain.py `sign`):
# libraries first, deepest first, then executables, all with the hardened
# runtime. With a team identity, library validation stays on (every library
# carries the same team). With "Sign to Run Locally" (ad-hoc) there is no team
# to match, so only the brain's executables get disable-library-validation, as
# Freefall's ad-hoc builds do. Nothing here asks the system for anything.
#
# Without the bundle the app still builds: Freefall then shows as unavailable
# unless the owner picks a development checkout in Settings.
set -eu

SRC="${SKYDIVE_FREEFALL_BUNDLE:-$HOME/Library/Caches/SkydiveRemote/freefall-bundle}/Freefall"
DEST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/Freefall"

if [ ! -x "$SRC/python/bin/python3" ] || [ ! -x "$SRC/freefall-client" ]; then
  echo "warning: Freefall is not bundled in this build. Run scripts/bundle-freefall.sh, then build again."
  rm -rf "$DEST"
  exit 0
fi

mkdir -p "$DEST"
rsync -a --delete "$SRC/" "$DEST/"

if [ "${CODE_SIGNING_ALLOWED:-NO}" != YES ] || [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  echo "note: code signing is off for this build; Freefall's files keep their own ad-hoc signatures."
  exit 0
fi
IDENTITY="$EXPANDED_CODE_SIGN_IDENTITY"

ENTS="${DERIVED_FILE_DIR}/FreefallBrain.entitlements"
mkdir -p "$DERIVED_FILE_DIR"
if [ "$IDENTITY" = "-" ]; then EXTRA='<key>com.apple.security.cs.disable-library-validation</key><true/>'; else EXTRA=''; fi
cat > "$ENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>$EXTRA</dict></plist>
PLIST
/usr/bin/plutil -lint -s "$ENTS"

LIBS="${DERIVED_FILE_DIR}/freefall-libs.txt"
EXES="${DERIVED_FILE_DIR}/freefall-exes.txt"
: > "$LIBS"
: > "$EXES"
# Mach-O files only, deepest first (codesign wants nested code before what loads it).
find "$DEST" -type f \( -name '*.so' -o -name '*.dylib' -o -perm -u+x \) -print \
  | awk -F/ '{ print NF "\t" $0 }' | sort -rn -k1,1 | cut -f2- \
  | while IFS= read -r f; do
      case "$(/usr/bin/file -b "$f")" in
        *Mach-O*executable*) echo "$f" >> "$EXES" ;;
        *Mach-O*) echo "$f" >> "$LIBS" ;;
      esac
    done

sign() { /usr/bin/codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"; }
tr '\n' '\0' < "$LIBS" | xargs -0 -n 64 sh -c 'exec /usr/bin/codesign --force --options runtime --timestamp=none --sign "$0" "$@"' "$IDENTITY"
while IFS= read -r f; do sign --entitlements "$ENTS" "$f"; done < "$EXES"

echo "Freefall embedded: $(wc -l < "$LIBS" | tr -d ' ') libraries and $(wc -l < "$EXES" | tr -d ' ') executables signed."

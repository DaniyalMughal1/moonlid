#!/bin/sh
# Skydive Remote: build the Freefall runtime the Mac app carries inside it, so
# Freefall needs no separate installation and no Python environment.
#
#   scripts/bundle-freefall.sh [CHECKOUT]
#
# CHECKOUT is a clone of Freefall at the pinned commit (default: the research
# checkout under ~/Library/Caches/SkydiveRemote). It must be clean: the
# bundle is built from what was reviewed, nothing else.
#
# This uses Freefall's own packager (scripts/dmg_brain.py) unchanged:
#   - CPython from python-build-standalone, pinned there by version and SHA-256
#     (downloaded once from github.com into the cache, checked, never replaced);
#   - the brain's dependencies, exactly the wheels in scripts/brain-lock.txt,
#     installed with --require-hashes --no-deps --only-binary from pypi.org;
#   - its check that no build-machine path is left inside.
# Then it adds the release freefall-client executor and the license files.
#
# Output (outside the repo; it is ~200 MB):
#   ~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/
#     python/bin/python3 ...   the runtime and the brain
#     freefall-client          the Mac executor
#     manifest.json            Freefall's record: runtime, commit, every wheel and hash
#     LICENSE, NOTICE.txt      Freefall's MIT license; where the rest are
#     SKYDIVE_BUNDLE.json      pin, sizes and hashes for SKYDIVE_RESULTS.md
# The Xcode build copies it into the app and signs it (scripts/embed-freefall.sh).
set -eu

PIN=a6bd2ef7f8ec3f9546e16b10a73d0e1864678286
CACHE_ROOT="${SKYDIVE_CACHE:-$HOME/Library/Caches/SkydiveRemote}"
CHECKOUT="${1:-$CACHE_ROOT/freefall-research/freefall}"
OUT="${SKYDIVE_FREEFALL_BUNDLE_ROOT:-$CACHE_ROOT/freefall-bundle}"
WORK="$OUT/work"

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }

[ "$(uname -m)" = arm64 ] || fail "Freefall's bundled runtime is Apple silicon only"
[ -d "$CHECKOUT/.git" ] || fail "no Freefall checkout at $CHECKOUT"
CHECKOUT="$(cd "$CHECKOUT" && pwd -P)"
HEAD="$(git -C "$CHECKOUT" rev-parse HEAD)"
[ "$HEAD" = "$PIN" ] || fail "the checkout is at $HEAD, not the pinned $PIN"
[ -z "$(git -C "$CHECKOUT" status --porcelain --untracked-files=no)" ] || fail "the checkout has local changes; bundle only the reviewed commit"

pick_python() {
  for p in "$CHECKOUT/.venv/bin/python" "$(command -v python3.13 || true)" "$(command -v python3.12 || true)" \
           "$(command -v python3.11 || true)" "$(command -v python3 || true)"; do
    [ -n "$p" ] && [ -x "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
      echo "$p"; return 0
    fi
  done
  return 1
}
HOST_PY="$(pick_python)" || fail "Freefall's packager needs Python 3.11+ on this Mac to run (not inside the app)"

step "Freefall executor (release build at ${PIN%"${PIN#???????}"})"
( cd "$CHECKOUT/app" && swift build -c release --product freefall-client >/dev/null )
CLIENT="$(cd "$CHECKOUT/app" && swift build -c release --show-bin-path)/freefall-client"
[ -x "$CLIENT" ] || fail "freefall-client did not build"

step "Runtime and brain (Freefall's packager: pinned CPython, hash-locked wheels)"
mkdir -p "$WORK"
STAGE="$WORK/Stage.app"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/Resources"
"$HOST_PY" -I "$CHECKOUT/scripts/dmg_brain.py" stage --app "$STAGE" --cache "$WORK/cache"
# The executor sits where the leak check looks for the binaries we build, so
# it gets the strict check (no build root, no home folder), then moves in.
mkdir -p "$STAGE/Contents/MacOS"
cp "$CLIENT" "$STAGE/Contents/MacOS/freefall-client"
strip -S "$STAGE/Contents/MacOS/freefall-client"

step "No build paths inside"
"$HOST_PY" -I "$CHECKOUT/scripts/dmg_brain.py" leaks --app "$STAGE"
mv "$STAGE/Contents/MacOS/freefall-client" "$STAGE/Contents/Resources/brain/freefall-client"

step "Licenses"
BRAIN="$STAGE/Contents/Resources/brain"
cp "$CHECKOUT/LICENSE" "$BRAIN/LICENSE"
PYLICENSE="$(cd "$BRAIN" && ls python/lib/python3.*/LICENSE.txt | head -1)"
[ -n "$PYLICENSE" ] || fail "the runtime's LICENSE.txt is missing"
cat > "$BRAIN/NOTICE.txt" <<EOF
Freefall ($PIN), bundled in Skydive Remote.
Freefall: MIT License, Copyright (c) 2026 Freefall contributors (LICENSE).
CPython: Python Software Foundation License ($PYLICENSE).
Each Python package's own license is in its .dist-info folder under
python/lib/python3.*/site-packages; manifest.json lists every package and hash.
See THIRD_PARTY_NOTICES.md in Skydive Remote's source for the summary.
EOF

"$HOST_PY" -I - "$BRAIN" "$PIN" <<'PY'
import hashlib, json, os, sys
from pathlib import Path
brain, pin = Path(sys.argv[1]), sys.argv[2]
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()
files = [p for p in brain.rglob("*") if p.is_file() and not p.is_symlink()]
manifest = json.loads((brain / "manifest.json").read_text())
out = {
    "freefall_commit": pin,
    "runtime": manifest["runtime"],
    "dependencies": len(manifest["dependencies"]),
    "files": len(files),
    "bytes": sum(p.stat().st_size for p in files),
    "freefall_client_sha256": sha(brain / "freefall-client"),
    "python3_sha256": sha(brain / "python/bin/python3"),
}
(brain / "SKYDIVE_BUNDLE.json").write_text(json.dumps(out, indent=2) + "\n")
print(f"    {out['files']} files, {out['bytes'] / 1e6:.0f} MB, {out['dependencies']} pinned packages")
PY

step "Smoke test (the bundled runtime imports the brain and its bridge)"
"$BRAIN/python/bin/python3" -I -B -c 'import freefall, freefall.cli, freefall.mcp, freefall.server; print("    freefall", getattr(freefall, "__version__", "?"))'
"$BRAIN/freefall-client" --help >/dev/null 2>&1 || "$BRAIN/freefall-client" help >/dev/null 2>&1 || true

rm -rf "$OUT/Freefall"
mv "$BRAIN" "$OUT/Freefall"
rm -rf "$STAGE"
step "Ready: $OUT/Freefall"
echo "    Build the Mac app; its 'Embed Freefall' step copies and signs this."

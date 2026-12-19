#!/bin/bash
# Builds the files of the Montage module of Harness Link: montage-darwin-arm64.tar.gz and its card montage.json.
#
# Run it ON AN APPLE SILICON MAC (the kit holds Mac programs and whisper.cpp is compiled here):
#
#   link/modules/montage/build-archive.sh [OUT_DIR]        # default OUT_DIR: ./montage-build
#
# Needs: Xcode Command Line Tools (xcode-select --install), cmake and git (brew install cmake git), curl, about
# 3 GB of free disk and a network connection. Nothing is installed outside OUT_DIR.
#
# The kit (the module folder on the Mac once installed):
#   montage.sh                 the commands Claude runs (render, transcribe, cache of projects), see its header
#   node/                      Node.js (official darwin-arm64 build, checked against its SHA-256)
#   hyperframes/               HyperFrames from npm, with its dependencies
#   whisper/whisper-cli        whisper.cpp compiled here with Metal (static, the Metal shaders embedded)
#   models/                    the Whisper large-v3-turbo model in ggml format, q5_0 (checked against its SHA-256)
#   licenses/                  the license of each component + THIRD_PARTY_LICENSES.txt (every npm package)
# Not in the kit: ffmpeg (HyperFrames uses the Mac's own: brew install ffmpeg) and the headless browser HyperFrames
# renders with (it downloads chrome-headless-shell on the first render, or with `montage.sh prepare`).
#
# Then: publish the archive (a release asset) and add its `url` to the card, or copy both to the server and run
#   maxxing devices modules add montage.json montage-darwin-arm64.tar.gz
set -euo pipefail

# ---- pinned versions: change them together, the SHA-256 values come from the projects' own published sums ----
NODE_VERSION=22.24.0
NODE_SHA256=3c50870c74752340f1413be9b5005f1b1d71dbbe8e1a890a9425568614a75b5b   # SHASUMS256.txt of nodejs.org
HYPERFRAMES_VERSION=0.10.52                                                      # npm, Apache-2.0
WHISPER_TAG=v1.9.6                                                               # github.com/ggml-org/whisper.cpp
WHISPER_COMMIT=00c1630c14fc8fc187aa4c5ae3975d81ac2e6517
MODEL=ggml-large-v3-turbo-q5_0.bin
MODEL_SHA256=394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2   # Git LFS oid on Hugging Face
MODEL_URL=https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODEL
MODULE_VERSION=${MODULE_VERSION:-1.0.0}
ARCHIVE=montage-darwin-arm64.tar.gz
MAX_BYTES=$((2 * 1024 * 1024 * 1024))                                            # the server's per-file limit

HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-./montage-build}

die() { echo "build-archive: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
# fetch <url> <file> <sha256>: downloads once, then checks the file against its SHA-256
fetch() {
  if [ ! -f "$2" ]; then
    curl -fL --retry 3 --proto '=https' -o "$2.part" "$1" || die "download failed: $1"
    mv "$2.part" "$2"
  fi
  [ "$(sha256_of "$2")" = "$3" ] || { rm -f "$2"; die "$2 does not match its SHA-256: run again to download it"; }
}

[ "$(uname -s)/$(uname -m)" = "Darwin/arm64" ] || die "run this on an Apple Silicon Mac (the module is darwin/arm64)"
for t in curl shasum tar git cmake xcrun; do command -v "$t" > /dev/null || die "$t is missing"; done
[ -f "$HERE/montage.sh" ] && [ -f "$HERE/../montage.json.example" ] || die "run it from a clone of the repository"

mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
DL=$OUT/downloads; SRC=$OUT/src; KIT=$OUT/kit
mkdir -p "$DL" "$SRC"
rm -rf "$KIT"; mkdir -p "$KIT/licenses" "$KIT/models" "$KIT/whisper"

step "Node.js $NODE_VERSION"
NODE_TGZ=node-v$NODE_VERSION-darwin-arm64.tar.gz
fetch "https://nodejs.org/dist/v$NODE_VERSION/$NODE_TGZ" "$DL/$NODE_TGZ" "$NODE_SHA256"
mkdir -p "$KIT/node"
tar -xzf "$DL/$NODE_TGZ" -C "$KIT/node" --strip-components 1
cp "$KIT/node/LICENSE" "$KIT/licenses/node.txt"
export PATH="$KIT/node/bin:$PATH"

step "HyperFrames $HYPERFRAMES_VERSION"
mkdir -p "$KIT/hyperframes"
# its own npm cache: nothing written to ~/.npm; the lock file stays in the kit as the record of what was installed
npm install --prefix "$KIT/hyperframes" --omit=dev --no-audit --no-fund --cache "$OUT/npm-cache" \
  "hyperframes@$HYPERFRAMES_VERSION"
"$KIT/hyperframes/node_modules/.bin/hyperframes" --version > /dev/null || die "hyperframes does not run"
rm -rf "$KIT/node/include" "$KIT/node/share"          # C headers and man pages: not needed to run
cp "$KIT/hyperframes/node_modules/hyperframes/LICENSE" "$KIT/licenses/hyperframes.txt" 2>/dev/null \
  || echo "Apache-2.0 (see https://github.com/heygen-com/hyperframes)" > "$KIT/licenses/hyperframes.txt"

step "Licenses of the npm packages"
# One line per package: name@version license. A GPL / AGPL / SSPL license (LGPL is fine) or none at all stops the
# build: Harness Maxxing ships under a CLA that does not allow them (CONTRIBUTING.md).
node - "$KIT/hyperframes/node_modules" "$KIT/licenses/THIRD_PARTY_LICENSES.txt" <<'JS'
const fs = require("fs"), path = require("path");
const [root, out] = process.argv.slice(2);
const rows = [], bad = [];
function walk(dir) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    if (!e.isDirectory() || e.name === ".bin") continue;
    const p = path.join(dir, e.name);
    if (e.name.startsWith("@")) { walk(p); continue; }
    const pj = path.join(p, "package.json");
    if (fs.existsSync(pj)) {
      const j = JSON.parse(fs.readFileSync(pj, "utf8"));
      let lic = j.license || (Array.isArray(j.licenses) ? j.licenses.map(l => l.type || l).join(" OR ") : "");
      if (typeof lic === "object") lic = lic.type || "";
      rows.push(`${j.name}@${j.version} ${lic || "UNKNOWN"}`);
      if (!lic || /(^|[^L])GPL|SSPL/i.test(lic) && !/MIT|Apache|BSD|ISC/i.test(lic)) bad.push(`${j.name}@${j.version} ${lic || "no license"}`);
    }
    if (fs.existsSync(path.join(p, "node_modules"))) walk(path.join(p, "node_modules"));
  }
}
walk(root);
rows.sort();
fs.writeFileSync(out, rows.join("\n") + "\n");
console.log(`${rows.length} packages listed in ${path.basename(out)}`);
if (bad.length) { console.error("licenses to check before shipping:\n  " + bad.join("\n  ")); process.exit(1); }
JS

step "whisper.cpp $WHISPER_TAG (Metal)"
if [ ! -d "$SRC/whisper.cpp/.git" ]; then
  git clone --depth 1 --branch "$WHISPER_TAG" https://github.com/ggml-org/whisper.cpp "$SRC/whisper.cpp"
fi
[ "$(git -C "$SRC/whisper.cpp" rev-parse HEAD)" = "$WHISPER_COMMIT" ] || die "whisper.cpp $WHISPER_TAG is not $WHISPER_COMMIT"
# static (no dylib to carry), Metal shaders inside the program, no -march=native so any Apple Silicon Mac runs it
cmake -S "$SRC/whisper.cpp" -B "$SRC/whisper.cpp/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DWHISPER_SDL2=OFF -DWHISPER_BUILD_TESTS=OFF \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0
cmake --build "$SRC/whisper.cpp/build" --config Release -j "$(sysctl -n hw.ncpu)" --target whisper-cli
cp "$SRC/whisper.cpp/build/bin/whisper-cli" "$KIT/whisper/whisper-cli"
cp "$SRC/whisper.cpp/LICENSE" "$KIT/licenses/whisper.cpp.txt"
# only system libraries may remain (/usr/lib, /System): anything else would be missing on another Mac
if otool -L "$KIT/whisper/whisper-cli" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/)'; then
  die "whisper-cli links a library outside macOS (above)"
fi

step "Whisper model $MODEL"
fetch "$MODEL_URL" "$DL/$MODEL" "$MODEL_SHA256"
cp "$DL/$MODEL" "$KIT/models/$MODEL"
cat > "$KIT/licenses/whisper-model.txt" <<EOF
$MODEL: OpenAI Whisper large-v3-turbo weights (MIT License, https://github.com/openai/whisper/blob/main/LICENSE),
converted to the ggml format and quantized to q5_0 by the whisper.cpp authors (MIT License,
https://huggingface.co/ggerganov/whisper.cpp). SHA-256 $MODEL_SHA256.
EOF

step "Script"
cp "$HERE/montage.sh" "$KIT/montage.sh"
chmod 755 "$KIT/montage.sh" "$KIT/whisper/whisper-cli"
"$KIT/montage.sh" selftest

step "Archive"
# COPYFILE_DISABLE and --no-mac-metadata: no ._ AppleDouble files and no extended attributes in the archive
rm -f "$OUT/$ARCHIVE"
COPYFILE_DISABLE=1 tar --no-mac-metadata -czf "$OUT/$ARCHIVE" -C "$KIT" .
SIZE=$(stat -f %z "$OUT/$ARCHIVE")
[ "$SIZE" -le "$MAX_BYTES" ] || die "$ARCHIVE is $SIZE bytes, over the 2 GiB limit of a module file"
SUM=$(sha256_of "$OUT/$ARCHIVE")

step "Card"
# the example card with this build's version, size and SHA-256; no url (add it once the archive is published)
node - "$HERE/../montage.json.example" "$OUT/montage.json" "$MODULE_VERSION" "$SIZE" "$SUM" <<'JS'
const fs = require("fs");
const [src, out, version, size, sha] = process.argv.slice(2);
const card = JSON.parse(fs.readFileSync(src, "utf8"));
card.version = version;
card.size_mb = Math.round(Number(size) / 1e6);
card.files[0].size = Number(size);
card.files[0].sha256 = sha;
fs.writeFileSync(out, JSON.stringify(card, null, 2) + "\n");
JS

printf '\nDone:\n  %s  (%s bytes, sha256 %s)\n  %s\n' "$OUT/$ARCHIVE" "$SIZE" "$SUM" "$OUT/montage.json"

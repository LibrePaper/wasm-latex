#!/usr/bin/env bash
# Build LaTeXML for LibrePaper's HTML preview and Visual editor: the engine of
# ../latexml-wasm on a fork of latexml-oxide that also reports which source range
# each piece of the page's text came from. Needs Docker and network access.
#
#   bash wasm-build/latexml-visual/build.sh EMPTY_DIRECTORY [--stage-only]
#
# The browser files end up in EMPTY_DIRECTORY/dist. With --stage-only the patched
# sources are left there and nothing is compiled.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
trial=${1:?Usage: bash build.sh EMPTY_DIRECTORY [--stage-only]}
mkdir -p "$trial"
trial=$(cd "$trial" && pwd)
[[ -z $(ls -A "$trial") ]] || { echo "Expected empty scratch directory: $trial" >&2; exit 1; }
ref="$here/oxide.ref"
field() { sed -n "s/^$1=//p" "$ref"; }

# The engine sources of this repository at the commit the patch was written for.
mkdir "$trial/src"
git -C "$repo" archive "$(field engine_commit)" | tar -x -C "$trial/src"

# The fork, without its Git metadata. Set OXIDE to a local clone to avoid the fetch.
git init -q --bare "$trial/oxide.git"
git -C "$trial/oxide.git" fetch -q --depth 1 "${OXIDE:-$(field repository)}" "$(field commit)"
mkdir "$trial/latexml-oxide"
git -C "$trial/oxide.git" archive "$(field commit)" | tar -x -C "$trial/latexml-oxide"

mkdir "$trial/latexml-provenance" "$trial/dist"
cp -R "$here/latexml-provenance/src" "$trial/latexml-provenance/"
cp "$here/Cargo.wasm.toml" "$trial/latexml-provenance/Cargo.toml"
# -p5 strips the folders named inside the patch, from where it was first written.
(cd "$trial" && git apply --no-index -p5 "$here/warm-origins.patch")
(cd "$trial/src" && git apply --no-index "$here/wasm-latex.patch")

# Reuse the engine's pinned SDK, kernel generation, C dependencies and linker.
# The sources are staged already, so its checkout and release receipt are left out.
cd "$trial/src/wasm-build"
sed -i '
  /^# Keep the compiler channel/,/^# source itself/d
  s/nightly-2026-08-02/1.100.1/g
' Dockerfile.latexml
sed -i '
  /^# Docker cache volumes/,/^git -C .* diff --quiet HEAD --/d
  # The engine otherwise silently embeds empty stubs when dumps are absent.
  /^# libxml\/libxslt/i test -s "$SOURCE"/resources/dumps/plain.*.dump.txt
  /^# libxml\/libxslt/i test -s "$SOURCE"/resources/dumps/latex.*.dump.txt
  s/_sources_len,_status/_sources_len,_status,_provenance_ptr,_provenance_len/
  s|Map=$DIST/latexml.map|Map=/tmp/latexml.map|
  s/latexml\.worker\.js/latexml-worker.js/g
  /^# Keep the generated source inputs/,$d
' build-latexml.sh

if [[ ${2:-} == --stage-only ]]; then exit 0; fi
image=$(docker build -q -f Dockerfile.latexml ..)
docker run --rm \
  -v "$trial/latexml-oxide:/compiler:ro" \
  -v "$trial/latexml-provenance:/latexml-provenance:ro" \
  -v "$trial/dist:/dist" -e LATEXML_DIST_DIR=/dist \
  -e RUSTUP_TOOLCHAIN=1.100.1 \
  -e CARGO_PROFILE_RELEASE_OPT_LEVEL=2 \
  -e CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 \
  -e CARGO_PROFILE_RELEASE_LTO=false \
  "$image" bash -ec 'cp -R /compiler /latexml-oxide && bash /src/wasm-build/build-latexml.sh'

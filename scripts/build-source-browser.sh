#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
vendor="$root/vendor/lightpanda"
revision=$(cat "$vendor/revision")
cache=${OPAL_SOURCE_BROWSER_CACHE:-"$root/.zig-cache/source-browser"}
checkout="$cache/lightpanda-$revision"
bin_dir=${1:-"$root/zig-out/bin"}
source_dir=${2:-"$root/zig-out/source-browser"}
zig=${ZIG:-zig}

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "The bundled source browser builds on Apple silicon macOS." >&2
    exit 1
fi

mkdir -p "$checkout" "$bin_dir" "$source_dir"
bin_dir=$(cd "$bin_dir" && pwd)
source_dir=$(cd "$source_dir" && pwd)
cd "$checkout"
if [[ ! -d .git ]]; then
    git init -q
fi
if ! git cat-file -e "$revision^{commit}" 2>/dev/null; then
    git fetch --depth=1 https://github.com/lightpanda-io/browser.git "$revision"
fi
if [[ "$(git rev-parse HEAD 2>/dev/null || true)" != "$revision" ]]; then
    git checkout --detach "$revision"
fi

# Recreate the patch from the pinned build file in this managed checkout on each build.
git show "$revision:build.zig" > build.zig
git apply "$vendor/build-helper.patch"
install -m 644 "$vendor/helper.zig" src/opal_source_helper.zig

export SDKROOT=${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}
export MACOSX_DEPLOYMENT_TARGET=13.0
if [[ -n "${OPAL_SOURCE_BROWSER_PKG_DIR:-}" ]]; then
    export ZIG_LOCAL_PKG_DIR="$OPAL_SOURCE_BROWSER_PKG_DIR"
fi
make download-v8
# Same flaky downloads as the main build, so the same retries.
ZIG="$zig" "$root/scripts/zig-fetch-retry.sh"
flags=(-Doptimize=fast -Dtarget=aarch64-macos.13.0 -Dcpu=apple_m1)
if [[ ! -s src/snapshot.bin ]]; then
    "$zig" build "${flags[@]}" snapshot_creator -- src/snapshot.bin.tmp
    mv src/snapshot.bin.tmp src/snapshot.bin
fi
"$zig" build "${flags[@]}" -Dsnapshot_path=../../snapshot.bin opal-source-helper

git archive --format=tar.gz --prefix=lightpanda/ --output="$source_dir/lightpanda-$revision.tar.gz" "$revision"
install -m 644 LICENSE LICENSING.md "$source_dir/"
install -m 644 "$vendor/revision" "$vendor/helper.zig" "$vendor/build-helper.patch" "$source_dir/"
install -m 644 "$root/scripts/build-source-browser.sh" "$source_dir/"
install -m 755 zig-out/bin/opal-source-helper "$bin_dir/opal-source-helper"

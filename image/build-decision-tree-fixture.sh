#!/usr/bin/env bash
# Build a clean-revision fixture without touching image/build.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
[[ $# == 1 ]] || { echo 'usage: image/build-decision-tree-fixture.sh <outdir>' >&2; exit 1; }
[[ $(uname -m) == x86_64 ]] || { echo 'native x86_64 host required' >&2; exit 1; }
for tool in cargo rustc gcc make musl-gcc flex bison bc cpio xz depmod curl patch flock sha256sum python3 file tar; do
  command -v "$tool" >/dev/null || { echo "missing prerequisite: $tool" >&2; exit 1; }
done
revision="$(git rev-parse HEAD)"
[[ -z $(git status --porcelain --untracked-files=all) ]] || { echo 'clean SDK tree required' >&2; exit 1; }
out="$(realpath -m -- "$1")"
# Source-tree output must be ignored, and never share the baseline producer.
case "$out/" in
  "$root/image/"*) echo 'output must not be inside image/' >&2; exit 1 ;;
  "$root/"*) git check-ignore -q -- "$out/" || { echo 'output must be ignored or outside source' >&2; exit 1; } ;;
esac
workspace="$out/image-workspaces/$revision"
mkdir -p "$workspace"
exec 9>"$workspace/.lock"
flock 9
# The lock covers source copy, staging, build, publication and verification.
rm -f "$out/fixture.json"
while IFS= read -r -d '' input; do
  relative="${input#image/}"
  mkdir -p "$workspace/$(dirname "$relative")"
  cp -f -- "$input" "$workspace/$relative"
done < <(git ls-files -z -- image)
cargo build --release --target x86_64-unknown-linux-musl -p detguest-agent
cargo build --release --target x86_64-unknown-linux-musl -p detguest-workloads --bin decision-tree
# Resolve Cargo's target directory, including CARGO_TARGET_DIR/config overrides.
target="$(cargo metadata --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
stage="$workspace/stage"
rm -rf -- "$stage"
mkdir -p "$stage/sbin" "$stage/opt" "$stage/etc/detguest"
cp -f "$target/x86_64-unknown-linux-musl/release/detguest-agent" "$stage/sbin/detguest-agent"
cp -f "$target/x86_64-unknown-linux-musl/release/decision-tree" "$stage/opt/decision-tree"
cp -f tests/vm/fixtures/decision-tree/boot.toml "$stage/etc/detguest/boot.toml"
"$workspace/build.sh" kernel
"$workspace/build.sh" initramfs "$stage"
[[ $(git rev-parse HEAD) == "$revision" && -z $(git status --porcelain --untracked-files=all) ]] || { echo 'SDK source changed during build' >&2; exit 1; }
for artifact in bzImage initramfs.cpio; do
  cp -f "$workspace/build/$artifact" "$out/$artifact.tmp"
  mv -f "$out/$artifact.tmp" "$out/$artifact"
done
python3 image/decision-tree-manifest.py "$out" --revision "$revision" --write

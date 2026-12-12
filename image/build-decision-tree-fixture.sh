#!/usr/bin/env bash
# Build a clean-revision fixture without touching image/build.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
[[ $# == 1 ]] || { echo 'usage: image/build-decision-tree-fixture.sh <outdir>' >&2; exit 1; }
[[ $(uname -m) == x86_64 ]] || { echo 'native x86_64 host required' >&2; exit 1; }
for tool in cargo rustc gcc make musl-gcc flex bison bc cpio xz depmod curl patch flock sha256sum python3 file tar; do
  command -v "$tool" >/dev/null || { echo "missing prerequisite: $tool" >&2; exit 1; }
done
revision="$(git rev-parse HEAD)"
[[ $revision =~ ^[0-9a-f]{40}$ ]] || { echo 'SHA-1 SDK source revision required' >&2; exit 1; }
check_source() {
  local status
  status="$(git status --porcelain --untracked-files=all)"
  [[ -z $status ]] || { echo 'clean SDK tree required' >&2; exit 1; }
  git ls-files -v -z | python3 -c 'import sys; entries=sys.stdin.buffer.read().split(b"\0"); sys.exit(any(e and (e[:1].islower() or e[:1] == b"S") for e in entries))' \
    || { echo 'index must not hide source changes' >&2; exit 1; }
}
check_source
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
git ls-files -z -- image/build.sh image/kernel.config 'image/patches/*.patch' > "$workspace/image-inputs"
while IFS= read -r -d '' input; do
  relative="${input#image/}"
  mkdir -p "$workspace/$(dirname "$relative")"
  cp -f -- "$input" "$workspace/$relative"
done < "$workspace/image-inputs"
# Build outputs share the fixture lock, even across checkouts/revisions with a
# caller-supplied CARGO_TARGET_DIR. No other producer can replace staged binaries.
target="$workspace/cargo-target"
cargo build --target-dir "$target" --release --target x86_64-unknown-linux-musl -p detguest-agent
cargo build --target-dir "$target" --release --target x86_64-unknown-linux-musl -p detguest-workloads --bin decision-tree
stage="$workspace/stage"
rm -rf -- "$stage"
mkdir -p "$stage/sbin" "$stage/opt" "$stage/etc/detguest"
cp -f "$target/x86_64-unknown-linux-musl/release/detguest-agent" "$stage/sbin/detguest-agent"
cp -f "$target/x86_64-unknown-linux-musl/release/decision-tree" "$stage/opt/decision-tree"
cp -f tests/vm/fixtures/decision-tree/boot.toml "$stage/etc/detguest/boot.toml"
# An interrupted extraction/build cannot poison the next cached attempt. A
# marker survives any failure, including SIGKILL; only a complete build clears it.
if [[ -f "$workspace/kernel-in-progress" ]]; then
  rm -rf -- "$workspace/build"
fi
touch "$workspace/kernel-in-progress"
"$workspace/build.sh" kernel
rm -f "$workspace/kernel-in-progress"
"$workspace/build.sh" initramfs "$stage"
[[ $(git rev-parse HEAD) == "$revision" ]] || { echo 'SDK revision changed during build' >&2; exit 1; }
check_source
for artifact in bzImage initramfs.cpio; do
  cp -f "$workspace/build/$artifact" "$out/$artifact.tmp"
  mv -f "$out/$artifact.tmp" "$out/$artifact"
done
python3 image/decision-tree-manifest.py "$out" --revision "$revision" --write

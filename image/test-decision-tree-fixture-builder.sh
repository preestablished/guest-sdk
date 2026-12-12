#!/usr/bin/env bash
# Native integration regression: two shared-output builders plus a baseline producer.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
[[ $(uname -m) == x86_64 ]] || { echo 'native x86_64 host required' >&2; exit 1; }
for tool in gcc make musl-gcc flex bison bc cpio xz depmod curl patch flock sha256sum python3 file tar; do
  command -v "$tool" >/dev/null || { echo "missing prerequisite: $tool" >&2; exit 1; }
done
mkdir -p "$root/target"
work="$(mktemp -d "$root/target/decision-tree-builder-test.XXXXXX")"
fixture="$work/fixture"
revision="$(git rev-parse HEAD)"
cargo build --release --target x86_64-unknown-linux-musl -p detguest-agent
cargo build --release --target x86_64-unknown-linux-musl -p detguest-workloads --bin decision-tree
target="$(cargo metadata --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
stage="$work/baseline-stage"
mkdir -p "$stage/sbin" "$stage/opt" "$stage/etc/detguest"
cp -f "$target/x86_64-unknown-linux-musl/release/detguest-agent" "$stage/sbin/detguest-agent"
cp -f "$target/x86_64-unknown-linux-musl/release/decision-tree" "$stage/opt/decision-tree"
cp -f tests/vm/fixtures/decision-tree/boot.toml "$stage/etc/detguest/boot.toml"
echo 'baseline producer only' > "$stage/etc/detguest/baseline-marker"
./image/build.sh all "$stage"
baseline() { sha256sum image/build/{bzImage,initramfs.cpio,kernel.provenance,kernel.final.config,.kernel-build-key}; }
kernel_files() { stat -c '%n %i %y %z' image/build/{bzImage,kernel.provenance,kernel.final.config,.kernel-build-key}; }
baseline > "$work/before.sha256"
kernel_files > "$work/kernel-before.stat"
# A fixture-only run catches writes that a concurrent baseline rebuild could mask.
./image/build-decision-tree-fixture.sh "$fixture"
baseline > "$work/fixture-only.sha256"
cmp "$work/before.sha256" "$work/fixture-only.sha256"
if cmp -s "$fixture/initramfs.cpio" image/build/initramfs.cpio; then
  echo 'fixture must differ from the marked baseline archive' >&2
  exit 1
fi
for artifact in bzImage initramfs.cpio; do
  cmp "$fixture/$artifact" "$fixture/image-workspaces/$revision/build/$artifact"
done
# Validate under the same workspace lock after each subprocess completes.
build_and_validate() {
  ./image/build-decision-tree-fixture.sh "$fixture"
  flock "$fixture/image-workspaces/$revision/.lock" python3 image/decision-tree-manifest.py "$fixture" --revision "$revision"
}
build_and_validate > "$work/first.log" 2>&1 & first=$!
build_and_validate > "$work/second.log" 2>&1 & second=$!
./image/build.sh initramfs "$stage" > "$work/baseline.log" 2>&1 & original=$!
failed=0
for pid in "$first" "$second" "$original"; do wait "$pid" || failed=1; done
[[ $failed == 0 ]] || { echo 'builder subprocess failed; inspect target/decision-tree-builder-test.*/ logs' >&2; exit 1; }
baseline > "$work/after.sha256"
cmp "$work/before.sha256" "$work/after.sha256"
kernel_files > "$work/kernel-after.stat"
cmp "$work/kernel-before.stat" "$work/kernel-after.stat"
python3 image/decision-tree-manifest.py "$fixture" --revision "$revision"
echo 'concurrent builders validated; baseline bytes and provenance unchanged'

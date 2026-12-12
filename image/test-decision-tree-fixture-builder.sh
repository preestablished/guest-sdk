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
# Rejection probes use a disposable clean checkout and never reach compilation.
scratch="$work/rejection-sdk"
git clone --quiet --shared "$root" "$scratch"
reject_out="$work/rejected-fixture"
expect_rejection() {
  local output
  if output="$(cd "$scratch" && ./image/build-decision-tree-fixture.sh "$1" 2>&1)"; then
    echo 'builder unexpectedly accepted a rejection probe' >&2
    exit 1
  fi
  [[ $output == *"$2"* && ! -e "$reject_out/fixture.json" ]] || { echo "$output" >&2; exit 1; }
}
echo 'untracked probe' > "$scratch/rejection-probe"
expect_rejection "$reject_out" 'clean SDK tree required'
rm -f "$scratch/rejection-probe"
expect_rejection image/build 'output must not be inside image/'
expect_rejection unsafe-output 'output must be ignored or outside source'
git -C "$scratch" update-index --assume-unchanged tests/vm/fixtures/decision-tree/boot.toml
echo 'hidden edit' >> "$scratch/tests/vm/fixtures/decision-tree/boot.toml"
expect_rejection "$reject_out" 'index must not hide source changes'

cargo build --locked --release --target x86_64-unknown-linux-musl -p detguest-agent
cargo build --locked --release --target x86_64-unknown-linux-musl -p detguest-workloads --bin decision-tree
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
python3 image/decision-tree-manifest.py "$fixture" --revision "$revision"
sha256sum "$fixture"/{bzImage,initramfs.cpio} > "$work/fixture-reference.sha256"
baseline > "$work/fixture-only.sha256"
cmp "$work/before.sha256" "$work/fixture-only.sha256"
if cmp -s "$fixture/initramfs.cpio" image/build/initramfs.cpio; then
  echo 'fixture must differ from the marked baseline archive' >&2
  exit 1
fi
for artifact in bzImage initramfs.cpio; do
  cmp "$fixture/$artifact" "$fixture/image-workspaces/$revision/build/$artifact"
done
# The serial invocation also proves the lock is held at manifest publication.
# A PATH shim observes the real builder; no production test hook is needed.
export DECISION_TREE_REAL_PYTHON="$(command -v python3)"
export DECISION_TREE_TEST_LOCK="$fixture/.lock"
mkdir -p "$work/bin"
cat > "$work/bin/python3" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == image/decision-tree-manifest.py && ${*: -1} == --write ]]; then
  if flock -n "$DECISION_TREE_TEST_LOCK" true; then
    echo 'fixture publication ran without its output lock' >&2
    exit 1
  fi
fi
exec "$DECISION_TREE_REAL_PYTHON" "$@"
SHIM
chmod +x "$work/bin/python3"
export PATH="$work/bin:$PATH"
# No concurrent writer can mask this lock probe.
./image/build-decision-tree-fixture.sh "$fixture"
# Validate under the same output lock after each subprocess completes.
build_and_validate() {
  ./image/build-decision-tree-fixture.sh "$fixture"
  flock "$fixture/.lock" python3 image/decision-tree-manifest.py "$fixture" --revision "$revision"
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
sha256sum "$fixture"/{bzImage,initramfs.cpio} > "$work/fixture-after.sha256"
cmp "$work/fixture-reference.sha256" "$work/fixture-after.sha256"
for artifact in bzImage initramfs.cpio; do
  cmp "$fixture/$artifact" "$fixture/image-workspaces/$revision/build/$artifact"
done
echo 'concurrent builders validated; baseline bytes and provenance unchanged'

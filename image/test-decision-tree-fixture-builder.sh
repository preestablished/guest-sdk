#!/usr/bin/env bash
# Native integration regression: two shared-output builders plus a baseline producer.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
source "$root/image/decision-tree-prereqs.sh"
decision_tree_native_preflight
mkdir -p "$root/target"
work="$(mktemp -d "$root/target/decision-tree-builder-test.XXXXXX")"
fixture="$work/fixture"
revision="$(git rev-parse HEAD)"
# Rejection probes use a disposable clean checkout and never reach compilation.
scratch="$work/rejection-sdk"
git clone --quiet --shared "$root" "$scratch"
reject_out="$work/rejected-fixture"
expect_rejection() {
  local output probe_out
  probe_out="$(cd "$scratch" && realpath -m -- "$1")"
  if output="$(cd "$scratch" && ./image/build-decision-tree-fixture.sh "$1" 2>&1)"; then
    echo 'builder unexpectedly accepted a rejection probe' >&2
    exit 1
  fi
  [[ $output == *"$2"* && ! -e "$probe_out/fixture.json" && ! -L "$probe_out/fixture.json" ]] \
    || { echo "$output" >&2; exit 1; }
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
stat -c '%n %i %y %z' image/build/initramfs.cpio > "$work/archive-before.stat"
# A fixture-only run catches writes that a concurrent baseline rebuild could mask.
./image/build-decision-tree-fixture.sh "${fixture#"$root"/}"
python3 image/decision-tree-manifest.py "$fixture" --revision "$revision"
sha256sum "$fixture"/{bzImage,initramfs.cpio} > "$work/fixture-reference.sha256"
baseline > "$work/fixture-only.sha256"
cmp "$work/before.sha256" "$work/fixture-only.sha256"
stat -c '%n %i %y %z' image/build/initramfs.cpio > "$work/archive-after.stat"
cmp "$work/archive-before.stat" "$work/archive-after.stat"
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
export DECISION_TREE_TEST_WITNESS="$work/publication-probe"
mkdir -p "$work/bin"
cat > "$work/bin/python3" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
manifest_script=${1:-}
if [[ ${manifest_script##*/} == decision-tree-manifest.py ]]; then
  for argument in "$@"; do
    if [[ $argument == --write ]]; then
      if flock -n "$DECISION_TREE_TEST_LOCK" true; then
        echo 'fixture publication ran without its output lock' >&2
        exit 1
      fi
      printf 'publication checked\n' >> "$DECISION_TREE_TEST_WITNESS"
    fi
  done
fi
exec "$DECISION_TREE_REAL_PYTHON" "$@"
SHIM
chmod +x "$work/bin/python3"
export PATH="$work/bin:$PATH"
# No concurrent writer can mask this lock probe.
./image/build-decision-tree-fixture.sh "$fixture"
[[ -s "$DECISION_TREE_TEST_WITNESS" ]] || { echo 'publication probe never ran' >&2; exit 1; }
stat -c '%n %i %y %z' image/build/initramfs.cpio > "$work/archive-after.stat"
cmp "$work/archive-before.stat" "$work/archive-after.stat"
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
if [[ $failed != 0 ]]; then
  for diagnostic in first.log second.log baseline.log; do
    printf 'Concurrent fixture diagnostic: %s\n' "$diagnostic" >&2
    cat "$work/$diagnostic" >&2 || true
  done
  exit 1
fi
[[ $(wc -l < "$DECISION_TREE_TEST_WITNESS") == 3 ]] \
  || { echo 'expected a publication probe for all three instrumented builders' >&2; exit 1; }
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

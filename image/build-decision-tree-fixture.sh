#!/usr/bin/env bash
# Build a clean-revision fixture without touching image/build.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
[[ $# == 1 ]] || { echo 'usage: image/build-decision-tree-fixture.sh <outdir>' >&2; exit 1; }
source "$root/image/decision-tree-prereqs.sh"
decision_tree_native_preflight
revision="$(git rev-parse HEAD)"
[[ $revision =~ ^[0-9a-f]{40}$ ]] || { echo 'SHA-1 SDK source revision required' >&2; exit 1; }
check_source() {
  local status
  status="$(git -c core.fileMode=true status --porcelain --untracked-files=all 9>&-)"
  [[ -z $status ]] || { echo 'clean SDK tree required' >&2; exit 1; }
  git ls-files -v -z 9>&- | python3 -c 'import sys; entries=sys.stdin.buffer.read().split(b"\0"); sys.exit(any(e and (e[:1].islower() or e[:1] == b"S") for e in entries))' 9>&- \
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
mkdir -p "$out"
[[ ! -L "$out/.lock" ]] || { echo 'symlinked fixture lock rejected' >&2; exit 1; }
exec 9>>"$out/.lock"
flock 9
# This output-owned lock covers the private workspace and publication together.
# Git/Cargo helpers close fd 9 so persistent helper services cannot retain it.
# Synchronous image/manifest writers retain it until their writes finish, even
# if the parent is interrupted. Read-only Python helpers do not need it.
python3 - "$out" "$workspace" 9>&- <<'PYCACHE'
from pathlib import Path
import sys
out, workspace = map(Path, sys.argv[1:])
paths = [out / "image-workspaces", workspace]
paths += [workspace / name for name in ["build", "cargo-target", "stage", "patches", "kernel-in-progress"]]
if any(path.is_symlink() for path in paths):
    raise SystemExit("symlinked private fixture path rejected")
build = workspace / "build"
if build.is_dir() and any(path.is_symlink() for path in build.iterdir()):
    raise SystemExit("symlinked private build output rejected")
PYCACHE
mkdir -p "$workspace"
rm -f "$out/fixture.json"
input_list="$(mktemp "$workspace/.image-inputs.XXXXXX")"
git ls-files -z -- image/build.sh image/kernel.config 'image/patches/*.patch' > "$input_list" 9>&-
while IFS= read -r -d '' input; do
  relative="${input#image/}"
  mkdir -p "$workspace/$(dirname "$relative")"
  cp -f --remove-destination -- "$input" "$workspace/$relative"
done < "$input_list"
rm -f "$input_list"
# Build outputs share the fixture lock, even across checkouts/revisions with a
# caller-supplied CARGO_TARGET_DIR. No other producer can replace staged binaries.
target="$workspace/cargo-target"
cargo build --locked --target-dir "$target" --release --target x86_64-unknown-linux-musl -p detguest-agent 9>&-
cargo build --locked --target-dir "$target" --release --target x86_64-unknown-linux-musl -p detguest-workloads --bin decision-tree 9>&-
stage="$workspace/stage"
rm -rf -- "$stage"
mkdir -p "$stage/sbin" "$stage/opt" "$stage/etc/detguest"
cp -f "$target/x86_64-unknown-linux-musl/release/detguest-agent" "$stage/sbin/detguest-agent"
cp -f "$target/x86_64-unknown-linux-musl/release/decision-tree" "$stage/opt/decision-tree"
file "$stage/opt/decision-tree" | grep -Eq 'static(ally|-pie) linked' \
  || { echo 'decision-tree must be statically linked' >&2; exit 1; }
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
artifact_tmp=''
trap 'if [[ -n $artifact_tmp ]]; then rm -f -- "$artifact_tmp"; fi' EXIT
# Filenames mirror ARTIFACTS in decision-tree-manifest.py.
for artifact in bzImage initramfs.cpio; do
  artifact_tmp="$(mktemp "$out/.${artifact}.XXXXXX")"
  cp -f "$workspace/build/$artifact" "$artifact_tmp"
  mv -f "$artifact_tmp" "$out/$artifact"
  artifact_tmp=''
done
python3 image/decision-tree-manifest.py "$out" --revision "$revision" --write

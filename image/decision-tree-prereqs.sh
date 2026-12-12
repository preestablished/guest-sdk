#!/usr/bin/env bash
# Shared native preflight: the regression must also keep its baseline producer
# on the native path before it invokes the production fixture builder.
decision_tree_native_preflight() {
  [[ $(uname -m) == x86_64 ]] || { echo 'native x86_64 host required' >&2; return 1; }
  local tool
  for tool in cargo rustc gcc make musl-gcc flex bison bc cpio xz depmod curl patch flock sha256sum python3 file tar; do
    command -v "$tool" >/dev/null || { echo "missing prerequisite: $tool" >&2; return 1; }
  done
}

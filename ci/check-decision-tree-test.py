#!/usr/bin/env python3
"""Fail if the exact acceptance test name disappears (including cfg erasure)."""
import argparse
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--pure", action="store_true")
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
if args.pure:
    command = ["cargo", "test", "-p", "detguest-workloads", "--bin", "decision-tree", "--", "--list"]
    name = "decision_tree_model_matches_published_state"
else:
    command = ["cargo", "test", "-p", "detguest-vmtest", "--test", "decision_tree_roundtrip", "--release", "--", "--ignored", "--list"]
    name = "decision_tree_region_and_branches_roundtrip"
output = subprocess.check_output(command, cwd=root, text=True)
if output.splitlines().count(f"{name}: test") != 1:
    raise SystemExit(f"missing exact test: {name}\n{output}")
if args.pure:
    ignored = subprocess.check_output(command + ["--ignored"], cwd=root, text=True)
    if f"{name}: test" in ignored.splitlines():
        raise SystemExit(f"pure acceptance test must not be ignored: {name}")
print(f"found exact test: {name}")

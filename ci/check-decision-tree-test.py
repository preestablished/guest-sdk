#!/usr/bin/env python3
"""Discover the exact fixture test and optionally execute that same selection."""
import argparse
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--pure", action="store_true")
parser.add_argument("--run", action="store_true", help="execute the verified exact selection")
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
if args.pure:
    command = ["cargo", "test", "-p", "detguest-workloads", "--bin", "decision-tree"]
    name = "decision_tree_model_matches_published_state"
    ignored_flags = []
else:
    command = ["cargo", "test", "-p", "detguest-vmtest", "--test", "decision_tree_roundtrip", "--release"]
    name = "decision_tree_region_and_branches_roundtrip"
    ignored_flags = ["--ignored"]
output = subprocess.check_output(command + ["--", *ignored_flags, "--list"], cwd=root, text=True)
if output.splitlines().count(f"{name}: test") != 1:
    raise SystemExit(f"missing exact test: {name}\n{output}")
if args.pure:
    ignored = subprocess.check_output(command + ["--", "--ignored", "--list"], cwd=root, text=True)
    if f"{name}: test" in ignored.splitlines():
        raise SystemExit(f"pure acceptance test must not be ignored: {name}")
print(f"found exact test: {name}", flush=True)
if args.run:
    subprocess.run(command + [name, "--", *ignored_flags, "--exact", "--nocapture", "--test-threads=1"],
                   cwd=root, check=True)

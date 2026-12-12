#!/usr/bin/env python3
"""Strict fixture metadata writer/validator; paths are always fixture-relative."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import os
import tempfile

FIXED_FIELDS = {"schema_version": 1, "layout_version": 1, "n": 8}
ARTIFACTS = ("bzImage", "initramfs.cpio")


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate field: {key}")
        result[key] = value
    return result


def validate(out, revision=None):
    data = json.loads((out / "fixture.json").read_text(), object_pairs_hook=unique)
    return validate_data(data, out, revision)


def validate_data(data, out, revision=None):
    if not isinstance(data, dict) or set(data) != set(FIXED_FIELDS) | {"sdk_revision", "artifacts"}:
        raise ValueError("unexpected manifest fields")
    for key, expected in FIXED_FIELDS.items():
        if type(data[key]) is not int or data[key] != expected:
            raise ValueError(f"invalid {key}")
    if not isinstance(data["sdk_revision"], str) or not re.fullmatch(r"[0-9a-f]{40}", data["sdk_revision"]):
        raise ValueError("invalid SDK revision")
    if revision is not None and data["sdk_revision"] != revision:
        raise ValueError("SDK revision mismatch")
    artifacts = data["artifacts"]
    if not isinstance(artifacts, list) or len(artifacts) != len(ARTIFACTS):
        raise ValueError("expected two artifacts")
    seen = set()
    for artifact in artifacts:
        if not isinstance(artifact, dict) or set(artifact) != {"filename", "sha256"}:
            raise ValueError("unexpected artifact fields")
        name, digest = artifact["filename"], artifact["sha256"]
        if not isinstance(name, str) or name not in ARTIFACTS or name in seen:
            raise ValueError("invalid or duplicate filename")
        seen.add(name)
        if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise ValueError("invalid digest")
        if hashlib.sha256((out / name).read_bytes()).hexdigest() != digest:
            raise ValueError(f"checksum mismatch: {name}")
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--revision")
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    if args.write:
        if args.revision is None:
            parser.error("--write requires --revision")
        data = dict(FIXED_FIELDS, sdk_revision=args.revision,
                    artifacts=[dict(filename=name, sha256=hashlib.sha256((args.out / name).read_bytes()).hexdigest())
                               for name in ARTIFACTS])
        validate_data(data, args.out, args.revision)
        fd, name = tempfile.mkstemp(prefix=".fixture-", suffix=".json", dir=args.out)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as temp:
                temp.write(json.dumps(data, indent=2) + "\n")
            os.replace(name, args.out / "fixture.json")
        except BaseException:
            Path(name).unlink(missing_ok=True)
            raise
        return
    validate(args.out, args.revision)


if __name__ == "__main__":
    main()

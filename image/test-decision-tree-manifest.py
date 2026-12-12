#!/usr/bin/env python3
"""Host-pure checks of the artifact/provenance boundary."""
import importlib.util
import json
from pathlib import Path
import sys
import subprocess
import tempfile
import unittest
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("manifest", Path(__file__).with_name("decision-tree-manifest.py"))
manifest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manifest)


class ManifestTests(unittest.TestCase):
    def test_writer_rejects_before_publication(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            for name in ["bzImage", "initramfs.cpio"]:
                (out / name).write_bytes(name.encode())
            command = [sys.executable, str(Path(__file__).with_name("decision-tree-manifest.py")),
                       str(out), "--write", "--revision"]
            self.assertNotEqual(subprocess.run(command + ["XYZ"], capture_output=True).returncode, 0)
            self.assertFalse((out / "fixture.json").exists())
            sentinel = out / "sentinel"
            sentinel.write_bytes(b"preserve")
            (out / "fixture.json").symlink_to(sentinel)
            subprocess.run(command + ["a" * 40], check=True)
            self.assertEqual(sentinel.read_bytes(), b"preserve")
            self.assertFalse((out / "fixture.json").is_symlink())
            published = (out / "fixture.json").read_bytes()
            self.assertNotEqual(subprocess.run(command + ["XYZ"], capture_output=True).returncode, 0)
            self.assertEqual((out / "fixture.json").read_bytes(), published)

    def test_strict_schema_and_hashes(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            for name in ["bzImage", "initramfs.cpio"]:
                (out / name).write_bytes(name.encode())
            data = dict(schema_version=1, layout_version=1, n=8, sdk_revision="a" * 40,
                        artifacts=[dict(filename=name, sha256=manifest.hashlib.sha256((out / name).read_bytes()).hexdigest())
                                   for name in ["bzImage", "initramfs.cpio"]])
            def check(value, revision="a" * 40):
                (out / "fixture.json").write_text(json.dumps(value))
                return manifest.validate(out, revision)
            self.assertEqual(check(data), data)
            mutations = [dict(data, extra=0), dict(data, n=True), dict(data, layout_version=2),
                         dict(data, schema_version=True), dict(data, schema_version=1.0),
                         dict(data, layout_version=True), dict(data, layout_version=1.0), dict(data, n=8.0),
                         dict(data, sdk_revision="b" * 40),
                         {k: v for k, v in data.items() if k != "n"}]
            mutations.append(dict(data, artifacts=[data["artifacts"][1], data["artifacts"][1]]))
            for filename in ["../bzImage", "dir/bzImage", "unknown"]:
                mutations.append(dict(data, artifacts=[dict(data["artifacts"][0], filename=filename), data["artifacts"][1]]))
            for digest in ["0" * 64, "G" * 64, "a" * 63]:
                mutations.append(dict(data, artifacts=[dict(data["artifacts"][0], sha256=digest), data["artifacts"][1]]))
            mutations.append(dict(data, artifacts=[dict(data["artifacts"][0], extra=0), data["artifacts"][1]]))
            for value in mutations:
                with self.subTest(value=value), self.assertRaises(ValueError):
                    check(value)
            with self.assertRaises(ValueError):
                check(dict(data, sdk_revision="A" * 40), revision=None)
            for raw in [json.dumps(data)[:-1] + ',"n":8}',
                        json.dumps(data).replace('"filename": "bzImage"', '"filename":"bzImage","filename":"bzImage"')]:
                (out / "fixture.json").write_text(raw)
                with self.assertRaises(ValueError):
                    manifest.validate(out)


if __name__ == "__main__":
    unittest.main()

# Decision-tree fixture

SD-SDK-01 owner response: **accepted and implemented here**. The scripted-decisions
consumer can reuse this guest, builder and contract without an SDK API change.
The final consumer pin must name the merged SDK commit; a branch SHA is suitable
for premerge testing only. Prospective orchestrator, histories and LLM consumers
can supply decisions and read the same region without adding a launch API.

Build on native x86_64 Linux with Rust stable, the
`x86_64-unknown-linux-musl` target, and build-essential, musl-tools, flex, bison,
bc, libelf-dev, libssl-dev, cpio, xz-utils, kmod, curl, patch, util-linux,
Python 3, file and tar. HTTPS access to the pinned kernel and Rust dependencies
is required. The workspace also requires the normal sibling control-plane
checkout for workspace metadata; neither the agent nor guest build graph depends
on its proto crate. Cargo builds use the committed lockfile with `--locked`.
No Docker or privileged build is used by this builder.

```sh
rustup target add x86_64-unknown-linux-musl &&
./image/build-decision-tree-fixture.sh target/decision-tree-fixture &&
python3 image/decision-tree-manifest.py target/decision-tree-fixture --revision "$(git rev-parse HEAD)"
```

The isolation regression deliberately rebuilds the normal `image/build`
baseline with a marked test stage, then checks it against concurrent fixture
builders. Run that regression in a dedicated build checkout if you need to
retain other generated baseline images. The production fixture builder itself
never writes there.

```sh
./image/test-decision-tree-fixture-builder.sh
```

The builder separately builds detguest-agent and the decision-tree bin as static
musl executables, stages the boot manifest, and invokes a private copy of the
existing image builder. It requires clean tracked and untracked source state;
ignored build outputs are allowed. Output must be outside source or in an
ignored output directory, and cannot be inside image/. Index entries that hide
changes (assume-unchanged or skip-worktree) are rejected. Only tracked kernel
build inputs are copied to
`<outdir>/image-workspaces/<sdk-revision>/`; an output-directory lock covers the
entire private build, staging, publication and digest check, including calls
from different revisions sharing an output. Cargo outputs live
in the private workspace, overriding caller target
directory settings so another checkout cannot replace binaries before staging.
An interrupted kernel build is discarded on retry. Different output directories
are independent. Existing image/build producers retain their original outputs.
Early prerequisite/source/cache rejection preserves any prior publication.
Accepted builds remove fixture.json before staging new inputs; later failure
leaves no success manifest. Check the builder's
exit status before validating with the expected source revision. Do not modify
the checkout while building.

Each SDK revision retains its own kernel and Cargo cache under image-workspaces.
To reclaim disk space, stop builders/readers using that output and remove obsolete
revision directories or the entire output directory. Cache cleanup is caller-owned;
the builder retains older revisions for reuse.

Output is `bzImage`, `initramfs.cpio`, and `fixture.json`. Consumers pin the clean
40-hex source revision and verify both SHA-256s before booting. Source provenance
does not promise byte-identical artifacts across independent builds. The exact
JSON schema is:

```json
{
  "schema_version": 1,
  "layout_version": 1,
  "n": 8,
  "sdk_revision": "<full lowercase 40-hex commit>",
  "artifacts": [
    {"filename": "bzImage", "sha256": "<64 lowercase hex>"},
    {"filename": "initramfs.cpio", "sha256": "<64 lowercase hex>"}
  ]
}
```

The validator rejects missing, extra or duplicate fields, duplicate/unknown
filenames, path separators, malformed hashes/revisions and checksum mismatches.
The builder publishes the JSON by atomic rename after both artifact copies.
Use a dedicated output for a consumer, or hold a shared `.lock` from before
validation until both artifacts have been loaded or copied into private storage.
Consumers sharing an output with other builders must hold that lock throughout;
waiting only for their own builder to finish does not protect later reads.
Do not treat old artifacts without valid metadata as a successful build.

The minimal plain-autostart manifest is committed at
`tests/vm/fixtures/decision-tree/boot.toml`:

```toml
boot_toml_version = 1
[autostart]
unit = 0
[[unit]]
id = 0
exec = "/opt/decision-tree"
log_mask = 0x1F
[[expected_region]]
name = "decision-tree.path"
layout_version = 1
```

Boot with detchannel and pv-pad enabled. Hold at agent Ready for unit 0 with at
least two registered regions (including SDK stats). Resolve `decision-tree.path`
by **name and layout version 1**, never by a physical address. Initially completed,
status, answers, branches, node and unused digests are zero; digest 0 is the FNV
basis. The guest polls pad port 0 until nonzero without any inject or frame mark.
Ready with pad zero is therefore a pre-decision snapshot root. Release it with
one deterministic pad set to 1. Pad is only the start signal. Snapshot/restore
and replay are consumer responsibilities; no host clock chooses a branch.

The eight fixed point names are `decision-tree.step.0` through
`decision-tree.step.7`, always in order. Proceed chooses branch 0. Workload kind
64 accepts argument 0 or 1, choosing that branch; packed values are 0x40 and
0x140 (`kind | arg << 8`). Other answers set status 2 and spin without completing
the choice. The worker must treat workload values opaquely. Publication or detcall
failure may return Proceed in the existing SDK, so acceptance must independently
require eight actual named query/answer pairs and all eight supplied nonzero
packed values. A matching digest alone does not prove serviced queries.

Each choice executes an actual branch with 32 or 96 fixed integer mixing
iterations kept observable with black_box. Node becomes `2*node + 1 + branch`.
Digest i+1 starts from digest i, then applies FNV-1a64 to the concatenation of
`step_u32_le`, `packed_answer_u32_le`, `node_u32_le`: XOR each byte, then multiply
by 0x100000001b3 with u64 wrapping. Do not hash the prior digest's bytes.
Digest 0 is 0xcbf29ce484222325.

The region contains exactly 132 bytes, explicitly little endian without padding:

| Byte range | Field |
| --- | --- |
| 0..4 | version u32 = 1 |
| 4..8 | capacity u32 = 8 |
| 8..12 | completed u32 |
| 12..16 | status u32: 0 waiting/running, 1 complete, 2 invalid answer |
| 16..48 | packed_answers [u32; 8] |
| 48..56 | branches [u8; 8] |
| 56..60 | node u32 |
| 60..132 | digests [u64; 9] |

The u64 sequence is unaligned. Decode bytes; never cast a repr(C) struct or u64
pointer over the region. Answer, branch, node and digest are published before
completed. Status becomes 1 before the eighth marker. Read at held frame
boundaries, where each step is complete. Exactly eight frame marks are emitted;
the process then spins deterministically with the RegionHandle retained and no
further frame marks, sleeps or wall-clock reads.

Independent Python decoder/model for a region read `data`:

```python
import struct
assert len(data) == 132
version, capacity, completed, status = struct.unpack_from('<4I', data)
assert (version, capacity) == (1, 8)
assert 0 <= completed <= 8 and status in (0, 1, 2)
assert (status == 1) == (completed == 8)
answers = struct.unpack_from('<8I', data, 16)
branches = data[48:56]
node, = struct.unpack_from('<I', data, 56)
digests = struct.unpack_from('<9Q', data, 60)
hash_value, expected_node = 0xcbf29ce484222325, 0
assert digests[0] == hash_value
for i in range(completed):
    packed = answers[i]
    assert packed in (0, 0x40, 0x140)
    branch = int(packed == 0x140)
    assert branches[i] == branch
    expected_node = 2 * expected_node + 1 + branch
    for byte in struct.pack('<3I', i, packed, expected_node):
        hash_value = ((hash_value ^ byte) * 0x100000001b3) & ((1 << 64) - 1)
    assert digests[i + 1] == hash_value
assert node == expected_node
assert all(x == 0 for x in answers[completed:])
assert all(x == 0 for x in branches[completed:])
assert all(x == 0 for x in digests[completed + 1:])
```

A is eight kind-64/arg-0 answers. B changes only zero-based decision 4 to arg 1.
Final nodes are 255 and 263. Every intermediate digest, including the basis:

| Index | A | B |
| --- | --- | --- |
| 0 | cbf29ce484222325 | cbf29ce484222325 |
| 1 | f5bb428f0b081fc4 | f5bb428f0b081fc4 |
| 2 | fb9523704c1f5406 | fb9523704c1f5406 |
| 3 | 9ef0763f6d39b1f3 | 9ef0763f6d39b1f3 |
| 4 | 9e7b26f504440b2f | 9e7b26f504440b2f |
| 5 | 70f228ed3c283994 | 0c7a200d1bb93380 |
| 6 | 4a672889a38f45ae | 3e53440445e04de4 |
| 7 | b1fcf357ff4dc787 | c6b279c301765d71 |
| 8 | 5b448a795c2972af | ede6d494287538d6 |

Run the pure contract and exact-name KVM acceptance gates:

```sh
python3 ci/check-decision-tree-test.py --pure --run &&
DETGUEST_VM_TESTS=1 python3 ci/check-decision-tree-test.py --run
```

The helper discovers and executes the same exact selection: pure test
`decision_tree_model_matches_published_state` or ignored VM test
`decision_tree_region_and_branches_roundtrip`. VM execution uses release mode
with `--ignored --exact --nocapture --test-threads=1`. Discovery without `--run`
never boots a VM. The ignored VM test fails on missing opt-in, KVM, tools, artifacts or build
failure. It checks initial bytes, every completed frame's model bytes, golden
vectors, exact query names/sequence, TableFaultPlan decisions, canonical answers,
FRAME_COUNTER writes and retention after completion. Hosted musl CI builds the
fixture and runs the concurrent-builder/baseline-isolation regression. The
self-hosted Intel/KVM `in_vm` lane executes the VM gate after main pushes; its
existing security restriction excludes pull requests. ARM can run the pure
model, but cannot substitute for these native x86 build/KVM gates.

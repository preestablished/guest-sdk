//! Plain Linux fixture acceptance: named region, real queries and frame exits.
use detguest_host::{FaultRule, InjectResponder, OwnedPayload, SinkOp, TableFaultPlan};
use detguest_vmtest::harness::{HarnessFaultPlan, StopReason, VmConfig, VmHarness};
use detguest_wire::{ports::PORT_INJECT, FaultDecision, RingId};
use std::{os::fd::AsRawFd, path::PathBuf, process::Command, time::Duration};

// Independent host model: explicit byte concatenation, never an unaligned cast.
fn model(choices: &[u32]) -> Vec<u8> {
    let mut answers = [0u32; 8];
    let mut branches = [0u8; 8];
    let mut digests = [0u64; 9];
    digests[0] = 0xcbf29ce484222325;
    let mut node = 0u32;
    for (i, &arg) in choices.iter().enumerate() {
        answers[i] = 64 | (arg << 8);
        branches[i] = arg as u8;
        node = node * 2 + 1 + arg;
        let bytes: Vec<_> = [i as u32, answers[i], node]
            .into_iter()
            .flat_map(u32::to_le_bytes)
            .collect();
        digests[i + 1] = bytes.into_iter().fold(digests[i], |hash, b| {
            (hash ^ u64::from(b)).wrapping_mul(1099511628211)
        });
    }
    let mut bytes = Vec::new();
    for field in [1, 8, choices.len() as u32, u32::from(choices.len() == 8)] {
        bytes.extend(field.to_le_bytes());
    }
    for answer in answers {
        bytes.extend(answer.to_le_bytes());
    }
    bytes.extend(branches);
    bytes.extend(node.to_le_bytes());
    for digest in digests {
        bytes.extend(digest.to_le_bytes());
    }
    assert_eq!(bytes.len(), 132);
    bytes
}

fn read_path(vm: &VmHarness) -> Vec<u8> {
    let channel = vm.channel.as_ref().expect("channel attached");
    let manifest = channel.read_manifest().expect("manifest readable");
    let region = manifest
        .resolve("decision-tree.path")
        .expect("retained named region");
    assert_eq!(region.layout_version, 1);
    assert_eq!(region.len, 132);
    let mut bytes = vec![0; 132];
    channel
        .read_region("decision-tree.path", 0, &mut bytes)
        .expect("read path by name");
    bytes
}

#[test]
#[ignore = "KVM tier: native x86_64 with DETGUEST_VM_TESTS=1"]
fn decision_tree_region_and_branches_roundtrip() {
    assert!(
        detguest_vmtest::vm_tests_enabled(),
        "set DETGUEST_VM_TESTS=1 for this acceptance gate"
    );
    assert!(detguest_vmtest::kvm_available(), "KVM must be accessible");
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap();
    let out = root.join("target/decision-tree-fixture");
    assert!(Command::new("./image/build-decision-tree-fixture.sh")
        .arg(&out)
        .current_dir(&root)
        .status()
        .expect("fixture builder prerequisites")
        .success());
    let revision = Command::new("git")
        .args(["rev-parse", "HEAD"])
        .current_dir(&root)
        .output()
        .expect("SDK revision");
    assert!(revision.status.success());
    let revision = String::from_utf8(revision.stdout).unwrap();
    let fixture_lock = std::fs::File::open(out.join(".lock")).expect("fixture output lock");
    // SAFETY: flock borrows a live file descriptor. Keep the file until all
    // VM loads finish, so a concurrent builder cannot replace either artifact.
    assert_eq!(
        unsafe { libc::flock(fixture_lock.as_raw_fd(), libc::LOCK_SH) },
        0
    );
    assert!(Command::new("python3")
        .arg("image/decision-tree-manifest.py")
        .arg(&out)
        .args(["--revision", revision.trim()])
        .current_dir(&root)
        .status()
        .expect("validate locked fixture")
        .success());
    let cfg = VmConfig::new(out.join("bzImage"), out.join("initramfs.cpio"));
    let goldens: [[u64; 9]; 2] = [
        [
            0xcbf29ce484222325,
            0xf5bb428f0b081fc4,
            0xfb9523704c1f5406,
            0x9ef0763f6d39b1f3,
            0x9e7b26f504440b2f,
            0x70f228ed3c283994,
            0x4a672889a38f45ae,
            0xb1fcf357ff4dc787,
            0x5b448a795c2972af,
        ],
        [
            0xcbf29ce484222325,
            0xf5bb428f0b081fc4,
            0xfb9523704c1f5406,
            0x9ef0763f6d39b1f3,
            0x9e7b26f504440b2f,
            0x0c7a200d1bb93380,
            0x3e53440445e04de4,
            0xc6b279c301765d71,
            0xede6d494287538d6,
        ],
    ];
    for (script, golden) in goldens.into_iter().enumerate() {
        let choices: Vec<_> = (0..8).map(|i| u32::from(script == 1 && i == 4)).collect();
        let rules = choices
            .iter()
            .enumerate()
            .map(|(i, &arg)| FaultRule {
                name_glob: format!("decision-tree.step.{i}"),
                occurrence: Some(0),
                decision: FaultDecision::Workload { kind: 64, arg },
            })
            .collect();
        let mut vm = VmHarness::new(&cfg).expect("build harness");
        vm.responder = InjectResponder::new(HarnessFaultPlan::Table(TableFaultPlan::new(rules)));
        let reason = vm.run_until(Duration::from_secs(60), |o| o.events.iter().any(|e| matches!(e.payload, OwnedPayload::Ready { unit: 0, region_count, .. } if region_count >= 2))).expect("boot to Ready");
        assert_eq!(
            reason,
            StopReason::Predicate,
            "plain-autostart Ready missing"
        );
        assert_eq!(read_path(&vm), model(&[]));
        assert!(vm.observed.frame_counter_writes.is_empty());
        assert!(!vm
            .observed
            .events
            .iter()
            .any(|e| matches!(e.payload, OwnedPayload::InjectQuery { .. })));
        // Observe fresh gate polls before starting the quiet hold. Host scheduling
        // delays must not consume a short interval before the guest can run.
        let reads_at_ready = vm.observed.pvpad_reads.len();
        assert_eq!(
            vm.run_until(Duration::from_secs(60), |o| {
                o.pvpad_reads.len() >= reads_at_ready + 2
                    || !o.frame_counter_writes.is_empty()
                    || o.events.iter().any(|e| {
                        matches!(
                            e.payload,
                            OwnedPayload::InjectQuery { .. } | OwnedPayload::FrameMark { .. }
                        )
                    })
            })
            .expect("observe start-gate polls"),
            StopReason::Predicate
        );
        assert!(
            vm.observed.pvpad_reads[reads_at_ready..]
                .iter()
                .filter(|&&(frame, port, value)| frame == 0 && port == 0 && value == 0)
                .count()
                >= 2
        );
        // Resume at the snapshot root while pad zero still holds the guest.
        assert_eq!(
            vm.run_until(Duration::from_millis(100), |o| {
                !o.frame_counter_writes.is_empty()
                    || o.events.iter().any(|e| {
                        matches!(
                            e.payload,
                            OwnedPayload::InjectQuery { .. } | OwnedPayload::FrameMark { .. }
                        )
                    })
            })
            .expect("hold zero-pad start gate"),
            StopReason::Timeout
        );
        vm.drain();
        assert!(!vm.observed.events.iter().any(|e| matches!(
            e.payload,
            OwnedPayload::InjectQuery { .. } | OwnedPayload::FrameMark { .. }
        )));
        assert_eq!(read_path(&vm), model(&[]));
        vm.pvpad().set_pad(0, 1);
        for completed in 1..=8 {
            let reason = vm
                .run_until(Duration::from_secs(60), |o| {
                    o.frame_counter_writes.len() >= completed
                })
                .expect("run to frame boundary");
            assert_eq!(reason, StopReason::Predicate);
            assert_eq!(vm.observed.frame_counter_writes.len(), completed);
            assert_eq!(read_path(&vm), model(&choices[..completed]));
            let &(frame, visible_events) = vm
                .observed
                .frame_boundary_event_counts
                .last()
                .expect("frame-boundary drain");
            assert_eq!(frame, completed as u32);
            let markers: Vec<_> = vm.observed.events[..visible_events]
                .iter()
                .filter_map(|e| match e.payload {
                    OwnedPayload::FrameMark { frame_index } if e.ring == RingId::W => {
                        Some(frame_index)
                    }
                    _ => None,
                })
                .collect();
            assert_eq!(markers, (1..=completed as u32).collect::<Vec<_>>());
        }
        let published = read_path(&vm);
        // The completed process must retain its region without more queries,
        // answers or markers. Validate the full traces after this hold too.
        assert_eq!(
            vm.run_until(Duration::from_millis(100), |_| false)
                .expect("retention run"),
            StopReason::Timeout
        );
        vm.drain();
        assert!(!vm
            .observed
            .events
            .iter()
            .any(|e| matches!(e.payload, OwnedPayload::WorkloadExited { .. })));
        assert_eq!(read_path(&vm), published);
        assert_eq!(vm.observed.frame_counter_writes.len(), 8);
        let markers: Vec<_> = vm
            .observed
            .events
            .iter()
            .filter_map(|e| match e.payload {
                OwnedPayload::FrameMark { frame_index } if e.ring == RingId::W => Some(frame_index),
                _ => None,
            })
            .collect();
        assert_eq!(markers, (1..=8).collect::<Vec<_>>());
        for (i, digest) in golden.iter().enumerate() {
            assert_eq!(&published[60 + i * 8..68 + i * 8], &digest.to_le_bytes());
        }
        assert_eq!(&published[56..60], &[255u32, 263][script].to_le_bytes());
        assert_eq!(
            vm.observed.frame_counter_writes,
            (1..=8).collect::<Vec<_>>()
        );
        let queries: Vec<_> = vm
            .observed
            .events
            .iter()
            .filter_map(|e| match e.payload {
                OwnedPayload::InjectQuery { iseq, name_id } if e.ring == RingId::W => {
                    Some((iseq, name_id))
                }
                _ => None,
            })
            .collect();
        assert_eq!(queries.len(), 8);
        let channel = vm.channel.as_ref().unwrap();
        assert_eq!(channel.unmatched_injects, 0);
        assert!(channel.pending_injects().is_empty());
        for (i, &(iseq, name_id)) in queries.iter().enumerate() {
            assert_eq!(iseq, (i + 1) as u32);
            assert_eq!(
                channel.intern_name(name_id),
                Some(format!("decision-tree.step.{i}").as_str())
            );
        }
        let expected: Vec<_> = choices
            .iter()
            .enumerate()
            .map(|(i, &arg)| ((i + 1) as u32, FaultDecision::Workload { kind: 64, arg }))
            .collect();
        assert_eq!(
            vm.responder.plan_mut().table_mut().unwrap().decisions,
            expected
        );
        let answers: Vec<_> = vm
            .sink
            .ops
            .iter()
            .filter_map(|op| match op {
                SinkOp::PioAnswer { port, value } if *port == PORT_INJECT => Some(*value),
                _ => None,
            })
            .collect();
        assert_eq!(
            answers,
            expected.iter().map(|(_, d)| d.pack()).collect::<Vec<_>>()
        );
    }
}

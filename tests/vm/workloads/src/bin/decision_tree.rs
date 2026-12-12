//! Fixed decision points and an explicitly encoded, snapshot-readable path.
use detguest_sdk::{self as sdk, FaultDecision, RegionFlags};
use std::ptr::{addr_of_mut, write_volatile};

const N: usize = 8;
const LEN: usize = 132;
const POINTS: [&str; N] = [
    "decision-tree.step.0",
    "decision-tree.step.1",
    "decision-tree.step.2",
    "decision-tree.step.3",
    "decision-tree.step.4",
    "decision-tree.step.5",
    "decision-tree.step.6",
    "decision-tree.step.7",
];
const BASIS: u64 = 0xcbf29ce484222325;
static mut PATH: [u8; LEN] = [0; LEN];

struct Path {
    bytes: [u8; LEN],
    completed: usize,
    node: u32,
    digest: u64,
}

impl Path {
    fn new() -> Self {
        let mut bytes = [0; LEN];
        bytes[0..4].copy_from_slice(&1u32.to_le_bytes());
        bytes[4..8].copy_from_slice(&(N as u32).to_le_bytes());
        bytes[60..68].copy_from_slice(&BASIS.to_le_bytes());
        Self {
            bytes,
            completed: 0,
            node: 0,
            digest: BASIS,
        }
    }

    fn choose(&mut self, decision: FaultDecision) -> Option<u8> {
        let branch = match decision {
            FaultDecision::Proceed => 0,
            FaultDecision::Workload { kind: 64, arg: 0 } => 0,
            FaultDecision::Workload { kind: 64, arg: 1 } => 1,
            _ => {
                self.bytes[12..16].copy_from_slice(&2u32.to_le_bytes());
                return None;
            }
        };
        let i = self.completed;
        assert!(i < N);
        self.node = 2 * self.node + 1 + u32::from(branch);
        let packed = decision.pack();
        for byte in (i as u32)
            .to_le_bytes()
            .into_iter()
            .chain(packed.to_le_bytes())
            .chain(self.node.to_le_bytes())
        {
            self.digest = (self.digest ^ u64::from(byte)).wrapping_mul(0x100000001b3);
        }
        self.bytes[16 + i * 4..20 + i * 4].copy_from_slice(&packed.to_le_bytes());
        self.bytes[48 + i] = branch;
        self.bytes[56..60].copy_from_slice(&self.node.to_le_bytes());
        self.bytes[68 + i * 8..76 + i * 8].copy_from_slice(&self.digest.to_le_bytes());
        self.completed += 1;
        if self.completed == N {
            self.bytes[12..16].copy_from_slice(&1u32.to_le_bytes());
        }
        self.bytes[8..12].copy_from_slice(&(self.completed as u32).to_le_bytes());
        Some(branch)
    }

    fn publish(&self) {
        // SAFETY: the process owns this static for its entire lifetime. Volatile
        // writes keep the externally read bytes observable. Publish completed last.
        unsafe {
            let dst = addr_of_mut!(PATH).cast::<u8>();
            for i in (0..LEN).filter(|i| !(8..12).contains(i)).chain(8..12) {
                write_volatile(dst.add(i), self.bytes[i]);
            }
        }
    }
}

fn park() -> ! {
    loop {
        std::hint::spin_loop();
    }
}

fn main() {
    sdk::init().expect("initialize decision-tree SDK");
    let mut path = Path::new();
    path.publish();
    // SAFETY: static storage stays mapped and pinned until power-off.
    let _region = unsafe {
        sdk::register_region(
            "decision-tree.path",
            1,
            addr_of_mut!(PATH).cast::<u8>(),
            LEN,
            RegionFlags::empty(),
        )
    }
    .expect("register decision-tree.path");
    while sdk::poll_input(0) == 0 {
        std::hint::spin_loop();
    }
    let mut scratch = 0u64;
    for point in POINTS {
        let decision = sdk::inject_point(point);
        let Some(branch) = path.choose(decision) else {
            path.publish();
            park();
        };
        if branch == 0 {
            for i in 0..32 {
                scratch = std::hint::black_box(scratch.rotate_left(7).wrapping_add(i));
            }
        } else {
            for i in 0..96 {
                scratch = std::hint::black_box(scratch.rotate_left(7).wrapping_add(i));
            }
        }
        path.publish();
        sdk::frame_mark();
    }
    park();
}

#[test]
fn decision_tree_model_matches_published_state() {
    // Independent reference serialization: no Path fields or digest helpers.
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
        let mut path = Path::new();
        let mut expected = vec![0u8; 132];
        expected[0..8].copy_from_slice(&[1, 0, 0, 0, 8, 0, 0, 0]);
        expected[60..68].copy_from_slice(&golden[0].to_le_bytes());
        assert_eq!(path.bytes.as_slice(), expected);
        let mut node = 0u32;
        let mut digest = golden[0];
        for i in 0..8 {
            let branch = u32::from(script == 1 && i == 4);
            let packed = 64 | (branch << 8);
            node = node * 2 + 1 + branch;
            let mut input = Vec::new();
            for value in [i as u32, packed, node] {
                input.extend(value.to_le_bytes());
            }
            for b in input {
                digest ^= u64::from(b);
                digest = digest.wrapping_mul(1099511628211);
            }
            assert_eq!(digest, golden[i + 1]);
            expected[16 + i * 4..20 + i * 4].copy_from_slice(&packed.to_le_bytes());
            expected[48 + i] = branch as u8;
            expected[56..60].copy_from_slice(&node.to_le_bytes());
            expected[68 + i * 8..76 + i * 8].copy_from_slice(&digest.to_le_bytes());
            expected[8..12].copy_from_slice(&((i + 1) as u32).to_le_bytes());
            if i == 7 {
                expected[12] = 1;
            }
            assert_eq!(
                path.choose(FaultDecision::Workload {
                    kind: 64,
                    arg: branch
                }),
                Some(branch as u8)
            );
            assert_eq!(path.bytes.as_slice(), expected);
        }
        assert_eq!(node, [255, 263][script]);
    }
}

#[test]
fn decision_tree_proceed_and_invalid_answers() {
    let mut path = Path::new();
    assert_eq!(path.choose(FaultDecision::Proceed), Some(0));
    assert_eq!(&path.bytes[16..20], &[0; 4]);
    assert_eq!(path.node, 1);
    let before = path.bytes;
    for decision in [
        FaultDecision::Workload { kind: 64, arg: 2 },
        FaultDecision::Workload { kind: 65, arg: 0 },
        FaultDecision::Platform { kind: 1, arg: 0 },
    ] {
        assert_eq!(path.choose(decision), None);
        let mut expected = before;
        expected[12] = 2;
        assert_eq!(path.bytes, expected);
    }
}

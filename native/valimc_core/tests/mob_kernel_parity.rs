//! The mob and item kernels give bit-identical results across their
//! optimisations (VMC-081d): randomized scenes run for a stretch of ticks and
//! everything the kernels return (positions, velocities, flags, contacts,
//! faults, pushes) is digested exactly (`{:?}` prints every float's shortest
//! round trip, the sign of zero included). The expected digests are the
//! kernel's before its optimisation (of what it says of a step and a landing
//! since VMC-042d, for items since VMC-097k, of a mob's herd since VMC-097c, of the
//! fluids it floats in since VMC-008b4 and of its movement efficiency since VMC-053r9,
//! too; of 26.4's falls, currents and sines since VMC-110e); a change in any scene's behaviour shows as that scene's digest. `MOB_PARITY_PRINT=1` prints the digests.

mod support;

use support::mob_scenes::{Kind, MIXED, Scene};

/// FNV-1a over what the kernel returned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Digest(u64);

impl Digest {
    fn new() -> Digest {
        Digest(0xcbf2_9ce4_8422_2325)
    }

    fn add(&mut self, text: &str) {
        for byte in text.bytes() {
            self.0 ^= byte as u64;
            self.0 = self.0.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
}

/// A crowd-heavy owner: two pens packed with animals among walkers.
const CROWDED: &[(Kind, usize)] = &[(Kind::Crowd, 70), (Kind::Walker, 10), (Kind::Idle, 10)];

const TICKS: usize = 60;

/// `(seed, mix, items)` and the digests of mobs and items.
const EXPECTED: &[(u64, bool, u64, u64)] = &[
    (1, false, 0xb3278831ea659c1a, 0x4f859baa21e9d2e0),
    (2, false, 0x61e177bbb1297774, 0x1266b3c761200c73),
    (3, false, 0x836dbab27bba107a, 0x1a7c6ab1b45c6190),
    (4, false, 0x64d99001d0aa6244, 0x6b7e6696e7b3b3c0),
    (5, true, 0x1ea3bb7135279e5b, 0x7c1e07620df18ea7),
    (6, true, 0x268216cf1b157254, 0x224aab95c6fa4b5b),
];

fn run(seed: u64, crowded: bool, restless: bool) -> (u64, u64) {
    let mix = if crowded { CROWDED } else { MIXED };
    let mut scene = Scene::new(seed, mix, 40);
    scene.restless = restless;
    let mut mobs = Digest::new();
    let mut items = Digest::new();
    // `MOB_PARITY_TRACE=PREFIX` writes every line digested, to compare runs.
    let mut trace = std::env::var("MOB_PARITY_TRACE").ok().map(|prefix| {
        std::io::BufWriter::new(std::fs::File::create(format!("{prefix}-{seed}")).unwrap())
    });
    let mut write = |line: &str| {
        if let Some(t) = trace.as_mut() {
            std::io::Write::write_all(t, line.as_bytes()).unwrap();
        }
    };
    let ticks = std::env::var("MOB_PARITY_TICKS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(TICKS);
    for _ in 0..ticks {
        let mut lines = Vec::new();
        let mut item_lines = Vec::new();
        scene.tick(
            &mut |kind, result, pushed, _| {
                let line = format!("{kind:?} {result:?} {pushed:?}\n");
                mobs.add(&line);
                lines.push(line);
            },
            &mut |result, _| {
                let line = format!("{result:?}\n");
                items.add(&line);
                item_lines.push(line);
            },
        );
        lines.append(&mut item_lines);
        for m in &scene.mobs {
            let line = format!("{:?}\n", m.velocity);
            mobs.add(&line);
            lines.push(line);
        }
        lines.iter().for_each(|l| write(l));
    }
    assert!(scene.rested > 0, "no mob of scene {seed} stands still");
    (mobs.0, items.0)
}

#[test]
fn mob_and_item_kernels_match_their_recorded_results() {
    let cases: &[(u64, bool)] = &[
        (1, false),
        (2, false),
        (3, false),
        (4, false),
        (5, true),
        (6, true),
    ];
    let print = std::env::var("MOB_PARITY_PRINT").is_ok();
    let mut failures = Vec::new();
    for &(seed, crowded) in cases {
        let (mobs, items) = run(seed, crowded, true);
        if print {
            println!("    ({seed}, {crowded}, 0x{mobs:016x}, 0x{items:016x}),");
        }
        match EXPECTED.iter().find(|e| e.0 == seed && e.1 == crowded) {
            Some(&(_, _, m, i)) if m == mobs && i == items => {}
            _ => failures.push((seed, crowded, mobs, items)),
        }
        // A mob that stands still takes its last step again to the bit.
        assert_eq!(run(seed, crowded, false), (mobs, items), "scene {seed}");
    }
    assert!(failures.is_empty(), "digests differ: {failures:x?}");
}

/// More scenes, to compare two builds' printed digests
/// (`MOB_PARITY_SEEDS`, `MOB_PARITY_TICKS`; `--ignored --nocapture`).
#[test]
#[ignore]
fn print_extended_digests() {
    let seeds: u64 = std::env::var("MOB_PARITY_SEEDS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(40);
    for seed in 1000..1000 + seeds {
        let (mobs, items) = run(seed, seed % 4 == 0, false);
        println!("{seed} 0x{mobs:016x} 0x{items:016x}");
    }
}

//! What a body passes tells the same whether its way was seen to be clear or
//! was walked (VMC-100): random short ways through air with a few blocks of
//! every kind in it, some cells unread.

use super::mob_scenes::{self, AIR};
use valimc_core::physics::player::contacts::{self, Body, Toucher};
use valimc_core::physics::player::paths::{Path, Visits, Walked};
use valimc_core::physics::player::pose::Dimensions;
use valimc_core::physics::source::States;
use valimc_core::physics::table::Context;

struct Random(u64);

impl Random {
    fn next(&mut self) -> f64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 40) as f64 / (1u64 << 24) as f64
    }

    fn up_to(&mut self, n: usize) -> usize {
        (self.next() * n as f64) as usize
    }

    fn within(&mut self, reach: f64) -> f64 {
        (self.next() - 0.5) * 2.0 * reach
    }
}

#[test]
fn a_clear_way_tells_what_a_walk_does() {
    let facts = mob_scenes::facts();
    let mut random = Random(7);
    let (mut clear, mut met) = (0, 0);
    for round in 0..15_000 {
        let mut cells = std::collections::HashMap::new();
        for x in -4..5 {
            for y in -4..6 {
                for z in -4..5 {
                    cells.insert([x, y, z], if y < 0 { mob_scenes::STONE } else { AIR });
                }
            }
        }
        for _ in 0..random.up_to(6) {
            let at = std::array::from_fn(|i| random.up_to(5) as i32 - if i == 1 { 1 } else { 2 });
            if random.up_to(12) == 0 {
                cells.remove(&at);
            } else {
                cells.insert(at, random.up_to(41) as u16);
            }
        }
        let source = States(cells);
        let size = Dimensions {
            width: [0.6, 0.25, 0.98, 1.4][random.up_to(4)],
            height: [1.8, 0.25, 0.7, 2.7][random.up_to(4)],
            eye: 0.2,
        };
        // On the ground and on whole blocks as often as not.
        let mut at = [random.within(1.0), random.next(), random.within(1.0)];
        if round % 2 == 0 {
            at[1] = 0.0;
        }
        let mut paths = Vec::new();
        for _ in 0..random.up_to(4) {
            let reach = [0.02, 0.3, 1.5][random.up_to(3)];
            let requested: [f64; 3] = std::array::from_fn(|_| random.within(reach));
            let mut moved = requested;
            moved[random.up_to(3)] = 0.0;
            let to = std::array::from_fn(|i| at[i] + moved[i]);
            paths.push(Path {
                from: at,
                to,
                axis: (random.up_to(3) > 0).then_some(requested),
            });
            at = to;
        }
        let catalog = [size];
        let body = Body {
            pose: 0,
            feet: at,
            flying: random.up_to(5) == 0,
            spectator: false,
            weaving: random.up_to(5) == 0,
            unpricked: random.up_to(5) == 0,
            snowproof: false,
            sinking: random.up_to(3) == 0,
        };
        let toucher = Toucher {
            body,
            grounded: random.up_to(2) == 0,
            careful: random.up_to(5) == 0,
            known_movement: [random.within(0.1), 0.0, 0.0],
            support_state: random.up_to(41) as u16,
        };
        let context = Context {
            fall_distance: random.next() * 4.0,
            ..Context::default()
        };
        let tells = |walked: Walked| {
            let slowing = contacts::slowing_walked(
                &source, &facts, &catalog, &paths, &walked, &context, &body,
            );
            let touched = contacts::touched_walked(
                &source, &facts, &catalog, &paths, &walked, &context, &toucher,
            );
            (format!("{slowing:?}"), format!("{touched:?}"))
        };
        let looked = Walked::new();
        if !paths.is_empty() && looked.clear(&source, &facts, &catalog, &paths, 0) {
            clear += 1;
        } else {
            met += 1;
        }
        let walk = Walked::of(Visits::walk(&catalog, &paths, 0));
        assert_eq!(
            tells(Walked::new()),
            tells(walk),
            "round {round}: {paths:?}"
        );
    }
    assert!(clear > 5_000 && met > 5_000, "{clear} clear, {met} not");
}

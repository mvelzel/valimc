//! The player's movement history (vanilla `Entity.movementThisTick`): the
//! paths moves took since the last tick, at most 100, and the ordered block
//! visits of a body along them (`checkInsideBlocks`).

use super::Fault;
use super::pose::{self, Dimensions};
use crate::facts::AIR;
use crate::physics::aabb::Aabb;
use crate::physics::facts::Facts;
use crate::physics::source::BlockSource;
use crate::physics::sweep;
use std::cell::OnceCell;

/// One recorded movement: from, to, and the pre-collision displacement whose
/// larger horizontal component orders the axes (none for a gap).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Path {
    pub from: [f64; 3],
    pub to: [f64; 3],
    pub axis: Option<[f64; 3]>,
}

pub type Paths = Vec<Path>;

const GAP_SQUARED: f64 = 9.999999439624929e-11;
const MAX_PATHS: usize = 100;

fn squared(v: [f64; 3]) -> f64 {
    v[0] * v[0] + v[1] * v[1] + v[2] * v[2]
}

fn sub(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

fn add(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
}

/// Native move admission: a substantially blocked tiny displacement does not
/// change the position.
pub fn records(actual: [f64; 3], requested: [f64; 3]) -> bool {
    let a = squared(actual);
    a > 1.0e-7 || squared(requested) - a < 1.0e-7
}

/// Record a move after collision; the 101st merges the oldest two.
pub fn record(paths: &mut Paths, from: [f64; 3], actual: [f64; 3], requested: [f64; 3]) {
    if !records(actual, requested) {
        return;
    }
    let path = Path {
        from,
        to: add(from, actual),
        axis: Some(requested),
    };
    if paths.len() >= MAX_PATHS {
        let merged = Path {
            from: paths[0].from,
            to: paths[1].to,
            axis: None,
        };
        paths.drain(0..2);
        paths.insert(0, merged);
    }
    paths.push(path);
}

/// The paths a tick visits: the recorded ones and the gap to the current
/// position, or the travel from `old` when none was recorded.
pub fn collect(paths: &[Path], old: [f64; 3], current: [f64; 3]) -> Paths {
    match paths.last() {
        None => vec![Path {
            from: old,
            to: current,
            axis: None,
        }],
        Some(last) => {
            let mut out = paths.to_vec();
            if squared(sub(current, last.to)) > GAP_SQUARED {
                out.push(Path {
                    from: last.to,
                    to: current,
                    axis: None,
                });
            }
            out
        }
    }
}

fn union(a: Aabb, b: Aabb) -> Aabb {
    Aabb::new(
        std::array::from_fn(|i| a.min[i].min(b.min[i])),
        std::array::from_fn(|i| a.max[i].max(b.max[i])),
    )
}

/// `body` grown to enclose every retained path's standing bodies and the
/// cell above their heads (inside-fluid contact reads it).
pub fn enclose(catalog: &[Dimensions], paths: &[Path], body: Aabb) -> Result<Aabb, Fault> {
    let mut out = body;
    for p in paths {
        for point in [p.from, p.to] {
            let g = pose::geometry(catalog, pose::STANDING, point)?;
            out = union(out, g.body.expand_towards([0.0, 1.0, 0.0]));
        }
    }
    Ok(out)
}

const EPSILON: f64 = 9.999999747378752e-6;

/// The cells one part of a path visits at most, twice what the largest body covers.
const MAX_VISITS: usize = 2 * sweep::MAX_CELLS as usize;

fn point_ok(p: [f64; 3]) -> bool {
    p.iter().all(|c| c.abs() <= 60_000_000.0)
}

fn vector_ok(v: [f64; 3]) -> bool {
    v.iter().all(|c| c.abs() <= 64.0)
}

/// The segments of a path: one line, or one per axis (Y, then the horizontal
/// axes with the larger displacement last) for a recorded move.
/// A straight part of a path: from, to.
type Segment = ([f64; 3], [f64; 3]);

fn segments(p: &Path) -> Result<Vec<Segment>, Fault> {
    let delta = sub(p.to, p.from);
    if !point_ok(p.from) || !point_ok(p.to) || !p.axis.is_none_or(vector_ok) || !vector_ok(delta) {
        return Err(Fault::Limit("body_contact_limit"));
    }
    match p.axis {
        Some(axis) if squared(delta) > 0.0 => {
            let order = if axis[0].abs() < axis[2].abs() {
                [1, 2, 0]
            } else {
                [1, 0, 2]
            };
            let mut current = p.from;
            let mut out = Vec::with_capacity(3);
            for i in order {
                if delta[i] != 0.0 {
                    let mut next = current;
                    next[i] += delta[i];
                    out.push((current, next));
                    current = next;
                }
            }
            Ok(out)
        }
        _ => Ok(vec![(p.from, p.to)]),
    }
}

/// A block visit: the cell, the crossing step it was found at, the body at
/// the segment's start and the segment's displacement.
#[derive(Clone, Copy, Debug)]
pub struct Visit {
    pub position: [i32; 3],
    pub step: u32,
    pub body: Aabb,
    pub delta: [f64; 3],
}

/// `Mth.square(0.9999900000002526)`.
const FAR: f64 = 0.9999900000002526 * 0.9999900000002526;

impl Visit {
    /// `isPrecise`: a short step meets a block only with its body there.
    pub fn precise(&self) -> bool {
        let [x, y, z] = self.position;
        let at = self.body.moved(self.delta).deflate(EPSILON);
        squared(self.delta) > FAR || at.intersects(&Aabb::block(x, y, z))
    }
}

/// Visit the blocks `pose`'s body passes along `paths` in vanilla's order,
/// each segment within a budget of 16 crossings per path (a path that runs
/// out ends with one visit of its end).
pub fn visit(
    catalog: &[Dimensions],
    paths: &[Path],
    pose: u8,
    visitor: &mut dyn FnMut(&Visit) -> Result<(), Fault>,
) -> Result<(), Fault> {
    if paths.len() > 101 {
        return Err(Fault::Limit("invalid_contact_paths"));
    }
    let mut attempts = 0usize;
    let mut line =
        |from: [f64; 3], to: [f64; 3], budget: i64, attempts: &mut usize| -> Result<i64, Fault> {
            let before = pose::geometry(catalog, pose, from)?;
            let after = pose::geometry(catalog, pose, to)?;
            let s = sweep::sweep(from, to, &after.body.deflate(EPSILON), MAX_VISITS)
                .ok_or(Fault::Limit("body_sweep_limit"))?;
            let delta = sub(to, from);
            let mut last = 0u32;
            for &(position, step) in &s.visits {
                if step as i64 >= budget {
                    return Ok(last as i64 + 1);
                }
                if *attempts >= 4 * MAX_VISITS {
                    return Err(Fault::Limit("body_contact_limit"));
                }
                *attempts += 1;
                visitor(&Visit {
                    position,
                    step,
                    body: before.body,
                    delta,
                })?;
                last = step;
            }
            if s.complete {
                Ok(last as i64 + 1)
            } else {
                Err(Fault::Limit("body_contact_limit"))
            }
        };
    for p in paths {
        let parts = segments(p)?;
        let mut budget = 16i64;
        for (from, to) in parts {
            budget -= line(from, to, budget, &mut attempts)?;
        }
        if budget <= 0 {
            line(p.to, p.to, 1, &mut attempts)?;
        }
    }
    Ok(())
}

/// The visits of a body along its paths, walked once for every contact
/// rule that reads them (`visit` replayed): the visits in order and the
/// fault that ended the walk early, which a replay meets after them.
pub struct Visits {
    list: Vec<Visit>,
    fault: Option<Fault>,
}

/// The visits of one body along its paths for every contact rule that reads
/// them, walked on first use, and not at all where the way is clear.
#[derive(Default)]
pub struct Walked {
    visits: OnceCell<Visits>,
    clear: OnceCell<bool>,
}

/// The most cells looked at to tell whether a way is clear.
const CLEAR_CELLS: i32 = 48;

impl Walked {
    pub fn new() -> Walked {
        Walked::default()
    }

    /// Walked already.
    pub fn of(visits: Visits) -> Walked {
        Walked {
            visits: visits.into(),
            clear: OnceCell::new(),
        }
    }

    /// The visits of `pose`'s body along `paths`.
    pub fn visits(&self, catalog: &[Dimensions], paths: &[Path], pose: u8) -> &Visits {
        self.visits
            .get_or_init(|| Visits::walk(catalog, paths, pose))
    }

    /// Whether the visits, not walked yet, are surely all of air: nothing but
    /// air is where the body passes, nearly always so. A walk stays in the box
    /// around the bodies at the ends of its paths, and one so small cannot
    /// fail.
    pub fn clear(
        &self,
        source: &dyn BlockSource,
        facts: &Facts,
        catalog: &[Dimensions],
        paths: &[Path],
        pose: u8,
    ) -> bool {
        self.visits.get().is_none()
            && *self
                .clear
                .get_or_init(|| clear(source, facts, catalog, paths, pose).unwrap_or(false))
    }
}

fn clear(
    source: &dyn BlockSource,
    facts: &Facts,
    catalog: &[Dimensions],
    paths: &[Path],
    pose: u8,
) -> Option<bool> {
    let first = pose::geometry(catalog, pose, paths.first()?.from).ok()?;
    let mut all = first.body;
    for p in paths {
        if !p.axis.is_none_or(vector_ok) {
            return None;
        }
        for point in [p.from, p.to] {
            all = union(all, pose::geometry(catalog, pose, point).ok()?.body);
        }
    }
    let low = all.min.map(|v| v.floor() as i32);
    let high = all.max.map(|v| v.floor() as i32);
    let size: [i32; 3] = std::array::from_fn(|i| high[i].saturating_sub(low[i]).saturating_add(1));
    let cells = size[0].saturating_mul(size[1]).saturating_mul(size[2]);
    if cells > CLEAR_CELLS || paths.len() > MAX_PATHS {
        return None;
    }
    for y in low[1]..=high[1] {
        for x in low[0]..=high[0] {
            for z in low[2]..=high[2] {
                if facts.flags(source.state(x, y, z)?) & AIR == 0 {
                    return Some(false);
                }
            }
        }
    }
    Some(true)
}

impl Visits {
    pub fn walk(catalog: &[Dimensions], paths: &[Path], pose: u8) -> Visits {
        let mut list = Vec::with_capacity(16);
        let fault = visit(catalog, paths, pose, &mut |v| {
            list.push(*v);
            Ok(())
        })
        .err();
        Visits { list, fault }
    }

    /// Whether `test` holds for a visit.
    pub fn any(&self, test: &mut dyn FnMut(&Visit) -> bool) -> bool {
        self.list.iter().any(test)
    }

    /// `visit`'s calls of `visitor` and its result, from the walk.
    pub fn replay(
        &self,
        visitor: &mut dyn FnMut(&Visit) -> Result<(), Fault>,
    ) -> Result<(), Fault> {
        for v in &self.list {
            visitor(v)?;
        }
        self.fault.map_or(Ok(()), Err)
    }
}

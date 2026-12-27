//! The mob turns of a group's sections in one call, on several threads
//! (VMC-100).
//!
//! `Valimc.World.MobTurns` puts the sections in the order of their turns. Two
//! that are close (`close`) may touch the same mobs, so the later one waits
//! for the earlier; all others share nothing but what `mob_tick` locks for a
//! moment. A thread that is free takes the ready section the longest chain of
//! turns waits for. What the turns do is what they would do one after another
//! in that order, however many threads there are.

use crate::mob_section::MobSectionRes;
use crate::mob_tick::{MobWorldRes, Turned, Turns};
use rustler::{Env, NifResult, ResourceArc, Term};
use std::collections::BinaryHeap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard};

/// The mobs whose turns are worth another thread: some 10 µs each, and a
/// thread costs about 30.
const WORTH: usize = 12;

/// The threads that help now, over all groups.
static HELPING: AtomicUsize = AtomicUsize::new(0);

/// Threads that may help, given back as this drops.
struct Helpers(usize);

impl Helpers {
    /// As many of `wanted` as the machine has cores left for, half of all at
    /// most: more hardly make the longest chain shorter, and take the cores of
    /// all else.
    fn ask(wanted: usize) -> Helpers {
        let cores = std::thread::available_parallelism().map_or(1, |n| n.get());
        let wanted = wanted.min(cores / 2);
        let free = |helping: usize| wanted.min((cores - 1).saturating_sub(helping));
        let before = HELPING.update(Ordering::AcqRel, Ordering::Acquire, |n| n + free(n));
        Helpers(free(before))
    }
}

impl Drop for Helpers {
    fn drop(&mut self) {
        HELPING.fetch_sub(self.0, Ordering::AcqRel);
    }
}

/// Whether the turns of two sections may touch the same mobs.
fn close(a: (i32, i32), b: (i32, i32)) -> bool {
    (a.0 - b.0).abs() < 3 && (a.1 - b.1).abs() < 3
}

/// What waits for what among sections in order, and what is ready.
struct Plan {
    /// How many turns before it each still waits for.
    waits: Vec<usize>,
    /// The later ones that wait for each.
    then: Vec<Vec<usize>>,
    /// The mobs that turn in the longest chain from each on.
    chain: Vec<usize>,
    /// Those that may start, the longest chain first and of equals the first.
    ready: BinaryHeap<(usize, std::cmp::Reverse<usize>)>,
    left: usize,
    failed: bool,
}

impl Plan {
    /// For sections `(key, how many mobs)`.
    fn new(sections: &[((i32, i32), usize)]) -> Plan {
        let n = sections.len();
        let mut plan = Plan {
            waits: vec![0; n],
            then: vec![Vec::new(); n],
            chain: vec![0; n],
            ready: BinaryHeap::new(),
            left: n,
            failed: false,
        };
        for i in (0..n).rev() {
            let (key, mobs) = sections[i];
            for (j, later) in sections.iter().enumerate().skip(i + 1) {
                if close(key, later.0) {
                    plan.then[i].push(j);
                    plan.waits[j] += 1;
                }
            }
            let after = plan.then[i].iter().map(|&j| plan.chain[j]).max();
            plan.chain[i] = mobs + 1 + after.unwrap_or(0);
        }
        for i in (0..n).filter(|&i| plan.waits[i] == 0) {
            plan.ready.push((plan.chain[i], std::cmp::Reverse(i)));
        }
        plan
    }

    /// The next to start.
    fn next(&mut self) -> Option<usize> {
        self.ready.pop().map(|(_, i)| i.0)
    }

    /// `i` is done.
    fn done(&mut self, i: usize) {
        self.left -= 1;
        for j in std::mem::take(&mut self.then[i]) {
            self.waits[j] -= 1;
            if self.waits[j] == 0 {
                self.ready.push((self.chain[j], std::cmp::Reverse(j)));
            }
        }
    }

    /// The threads that find something to do besides the caller's: no more
    /// than the longest chain fits into all the turns, for the rest would
    /// only wait, and no more than the mobs are worth.
    fn helpers(&self, mobs: usize) -> usize {
        let longest = self.chain.iter().copied().max().unwrap_or(1);
        let all = mobs + self.left;
        all.div_ceil(longest).min(mobs / WORTH).saturating_sub(1)
    }

    fn over(&self) -> bool {
        self.left == 0 || self.failed
    }
}

/// Does `work` for each section as `plan` allows, on this thread and `helpers`
/// more. Whether all of it worked: after one that did not, nothing
/// more starts.
fn run(plan: Plan, helpers: usize, work: impl Fn(usize) -> bool + Sync) -> bool {
    let plan = Mutex::new(plan);
    let woken = Condvar::new();
    let lock = || -> MutexGuard<Plan> { plan.lock().unwrap_or_else(|e| e.into_inner()) };
    let turn = || {
        let mut plan = lock();
        while !plan.over() {
            let Some(i) = plan.next() else {
                plan = woken.wait(plan).unwrap_or_else(|e| e.into_inner());
                continue;
            };
            drop(plan);
            let worked = catch_unwind(AssertUnwindSafe(|| work(i))).unwrap_or(false);
            plan = lock();
            plan.failed |= !worked;
            plan.done(i);
            // One of what is ready is this thread's own.
            if plan.over() {
                woken.notify_all();
            } else {
                (1..plan.ready.len()).for_each(|_| woken.notify_one());
            }
        }
    };
    std::thread::scope(|scope| {
        for _ in 0..helpers {
            scope.spawn(turn);
        }
        turn();
    });
    !plan.into_inner().unwrap_or_else(|e| e.into_inner()).failed
}

/// A section's call: its key, its mobs, its simulated chunks, its random, its
/// extras (`mob_section_tick`'s) and how many mobs may turn.
type Call<'a> = (
    (i32, i32),
    ResourceArc<MobSectionRes>,
    Term<'a>,
    i64,
    Term<'a>,
    usize,
);

/// The turns of the group's sections `calls`, in their order, over its `world`
/// in game tick `tick`: `[what mob_section_tick returns]`, by call.
#[rustler::nif(schedule = "DirtyCpu")]
fn mob_sections_tick<'a>(
    env: Env<'a>,
    world: ResourceArc<MobWorldRes>,
    tick: i64,
    calls: Vec<Call<'a>>,
) -> NifResult<Vec<Term<'a>>> {
    let bad = || rustler::Error::BadArg;
    let mut sections = Vec::with_capacity(calls.len());
    let mut turns = Vec::with_capacity(calls.len());
    for (key, res, mask, random, extra, mobs) in calls {
        sections.push((key, mobs));
        let call = Turns::decode(res, Some(tick), mask, random, extra)?;
        turns.push((Mutex::new(Some(call)), Mutex::new(None::<Turned>)));
    }
    let mobs: usize = sections.iter().map(|s| s.1).sum();
    let plan = Plan::new(&sections);
    let helpers = Helpers::ask(plan.helpers(mobs));
    let worked = run(plan, helpers.0, |i| {
        let (call, did) = &turns[i];
        let call = call.lock().ok().and_then(|mut c| c.take());
        let turned = call.and_then(|call| call.take(&world).ok());
        let worked = turned.is_some();
        did.lock().is_ok_and(|mut did| {
            *did = turned;
            worked
        })
    });
    drop(helpers);
    if !worked {
        return Err(bad());
    }
    turns
        .into_iter()
        .map(|(_, did)| {
            let did = did.into_inner().ok().flatten().ok_or_else(bad)?;
            did.encode(env)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn order(threads: usize) -> Vec<usize> {
        let mut sections: Vec<_> = (0..12)
            .flat_map(|x| (0..12).map(move |z| ((x, z), ((x * 7 + z * 3) % 11) as usize)))
            .collect();
        sections.sort_by_key(|&((x, z), _)| (x % 3, z % 3, x, z));
        let done = Mutex::new(Vec::new());
        assert!(run(Plan::new(&sections), threads, |i| {
            done.lock().unwrap().push(i);
            true
        }));
        let done = done.into_inner().unwrap();
        let mut at = vec![0; sections.len()];
        done.iter().enumerate().for_each(|(n, &i)| at[i] = n);
        for (i, a) in sections.iter().enumerate() {
            for (j, b) in sections.iter().enumerate().skip(i + 1) {
                assert!(!close(a.0, b.0) || at[i] < at[j], "{a:?} before {b:?}");
            }
        }
        done
    }

    #[test]
    fn close_sections_keep_their_order_on_any_number_of_threads() {
        for threads in [0, 1, 7] {
            let mut all = order(threads);
            all.sort_unstable();
            assert_eq!(all, (0..144).collect::<Vec<_>>());
        }
    }

    #[test]
    fn only_threads_that_find_something_to_do_help() {
        let row = |apart: i32| -> Vec<_> { (0..4).map(|x| ((x * apart, 0), 99)).collect() };
        assert_eq!(Plan::new(&row(1)).helpers(396), 0);
        assert_eq!(Plan::new(&row(3)).helpers(396), 3);
        assert_eq!(Plan::new(&row(3)).helpers(WORTH), 0);
        assert_eq!(Plan::new(&[]).helpers(0), 0);
    }

    #[test]
    fn nothing_starts_after_a_failure_or_a_panic() {
        let sections = [((0, 0), 1), ((1, 0), 1), ((2, 0), 1)];
        for panics in [false, true] {
            let last = AtomicUsize::new(0);
            assert!(!run(Plan::new(&sections), 2, |i| {
                last.fetch_max(i, Ordering::SeqCst);
                assert!(i != 1 || !panics);
                i != 1
            }));
            assert_eq!(last.into_inner(), 1);
        }
    }

    #[test]
    fn no_more_threads_help_than_there_are_cores() {
        let cores = std::thread::available_parallelism().map_or(1, |n| n.get());
        let (a, b) = (Helpers::ask(1000), Helpers::ask(1000));
        assert!(a.0 + b.0 < cores);
        drop((a, b));
        assert_eq!(Helpers::ask(1).0, 1.min(cores / 2));
    }
}

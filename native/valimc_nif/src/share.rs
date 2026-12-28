//! The threads that help a group with one call (VMC-100): there are only so
//! many for all groups together, and each call shares its work among those it
//! gets and the thread it came on.

use std::sync::atomic::{AtomicUsize, Ordering};

/// The threads that help now, over all groups.
static HELPING: AtomicUsize = AtomicUsize::new(0);

/// Threads that may help, given back as this drops.
pub(crate) struct Helpers(pub(crate) usize);

impl Helpers {
    /// As many of `wanted` as the machine has cores left for, half of all at
    /// most: more hardly make the longest chain shorter, and take the cores of
    /// all else.
    pub(crate) fn ask(wanted: usize) -> Helpers {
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

/// `work` on this thread and `helpers` more, each given what hands out the next
/// of `count` pieces, every piece once: what each thread's returned. A thread
/// that panics makes this one panic.
pub(crate) fn share<T: Send>(
    helpers: usize,
    count: usize,
    work: impl Fn(&dyn Fn() -> Option<usize>) -> T + Sync,
) -> Vec<T> {
    let taken = AtomicUsize::new(0);
    let next = || Some(taken.fetch_add(1, Ordering::Relaxed)).filter(|&i| i < count);
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..helpers).map(|_| scope.spawn(|| work(&next))).collect();
        let own = work(&next);
        let done = threads.into_iter().map(|t| {
            let joined = t.join();
            joined.unwrap_or_else(|e| std::panic::resume_unwind(e))
        });
        std::iter::once(own).chain(done).collect()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_piece_is_done_once_on_any_number_of_threads() {
        for helpers in [0, 1, 5] {
            let done = share(helpers, 100, |next| {
                std::iter::from_fn(next).collect::<Vec<_>>()
            });
            assert_eq!(done.len(), helpers + 1);
            let mut all = done.concat();
            all.sort_unstable();
            assert_eq!(all, (0..100).collect::<Vec<_>>());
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

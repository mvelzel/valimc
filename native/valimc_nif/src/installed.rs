//! Facts installed for the whole VM, and their replacement when a world's data
//! packs change the tags they were made from (VMC-008b1).
//!
//! The first install of a cell is in force at once. A later one waits
//! (`Cell::install`) until `facts_commit` puts everything that waits in force in
//! one step, which Elixir does while no group ticks. Readers pay one atomic load.
//!
//! What a commit replaces stays readable: a call that began before it may still
//! hold it. `facts_retire` frees what was replaced longer than `GRACE` ago; no
//! call runs that long, and nothing keeps a `&'static` of a cell between calls
//! (`Cell::share` is for those that keep one).

use std::any::Any;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

const GRACE: Duration = Duration::from_secs(60);

type Replaced = (Instant, Box<dyn Any + Send>);
type Commit = Box<dyn FnOnce() -> Option<Box<dyn Any + Send>> + Send>;

/// What a commit puts in force: per cell the last install that waits.
static WAITING: Mutex<Vec<(usize, Commit)>> = Mutex::new(Vec::new());
static REPLACED: Mutex<Vec<Replaced>> = Mutex::new(Vec::new());

pub(crate) struct Cell<T: Send + Sync + 'static> {
    current: AtomicPtr<T>,
    waiting: Mutex<Option<Arc<T>>>,
}

impl<T: Send + Sync + 'static> Cell<T> {
    pub(crate) const fn new() -> Self {
        Cell {
            current: AtomicPtr::new(null_mut()),
            waiting: Mutex::new(None),
        }
    }

    /// The value in force; the caller's NIF call must end before it is freed.
    pub(crate) fn get(&self) -> Option<&'static T> {
        // SAFETY: the pointer is of an `Arc` this cell owns a count of, which is
        // given up `GRACE` after the value was replaced.
        unsafe { self.current.load(Ordering::Acquire).as_ref() }
    }

    /// The value in force, to keep.
    pub(crate) fn share(&self) -> Option<Arc<T>> {
        let value = self.current.load(Ordering::Acquire);
        if value.is_null() {
            return None;
        }
        // SAFETY: as in `get`, the count the cell owns is still held.
        unsafe {
            Arc::increment_strong_count(value);
            Some(Arc::from_raw(value))
        }
    }

    /// The value the next commit puts in force, or the one that is: what facts
    /// made of other facts are made from.
    pub(crate) fn newest(&self) -> Option<Arc<T>> {
        let waiting = self.waiting.lock().unwrap_or_else(PoisonError::into_inner);
        waiting.clone().or_else(|| self.share())
    }

    /// Puts `value` in force if the cell is empty (`true`), and else has it wait
    /// for the next commit.
    pub(crate) fn install(&'static self, value: T) -> bool {
        let value = Arc::new(value);
        let fresh = Arc::into_raw(value.clone()).cast_mut();
        if self
            .current
            .compare_exchange(null_mut(), fresh, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            return true;
        }
        // SAFETY: `fresh` came from `into_raw` just now and nobody took it.
        drop(unsafe { Arc::from_raw(fresh) });
        *self.waiting.lock().unwrap_or_else(PoisonError::into_inner) = Some(value);
        let key = self as *const Self as usize;
        let mut waiting = WAITING.lock().unwrap_or_else(PoisonError::into_inner);
        if waiting.iter().all(|(cell, _)| *cell != key) {
            waiting.push((key, Box::new(move || self.commit())));
        }
        false
    }

    fn commit(&self) -> Option<Box<dyn Any + Send>> {
        let next = self
            .waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()?;
        let old = self
            .current
            .swap(Arc::into_raw(next).cast_mut(), Ordering::AcqRel);
        // SAFETY: the cell's own count of the value it held.
        (!old.is_null()).then(|| Box::new(unsafe { Arc::from_raw(old) }) as Box<dyn Any + Send>)
    }
}

/// Puts every install that waits in force: how many.
#[rustler::nif]
fn facts_commit() -> usize {
    let waiting = std::mem::take(&mut *WAITING.lock().unwrap_or_else(PoisonError::into_inner));
    let mut replaced = REPLACED.lock().unwrap_or_else(PoisonError::into_inner);
    let now = Instant::now();
    let count = waiting.len();
    replaced.extend(
        waiting
            .into_iter()
            .filter_map(|(_, commit)| commit())
            .map(|old| (now, old)),
    );
    count
}

/// Frees the facts replaced longer than a minute ago: how many are left.
#[rustler::nif(schedule = "DirtyCpu")]
fn facts_retire() -> usize {
    let mut replaced = REPLACED.lock().unwrap_or_else(PoisonError::into_inner);
    let (old, kept) = std::mem::take(&mut *replaced)
        .into_iter()
        .partition(|(since, _)| since.elapsed() >= GRACE);
    *replaced = kept;
    let left = replaced.len();
    drop(replaced);
    drop::<Vec<Replaced>>(old);
    left
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_later_install_waits_for_the_commit() {
        static CELL: Cell<u32> = Cell::new();
        assert!(CELL.get().is_none() && CELL.newest().is_none());
        assert!(CELL.install(1));
        assert!(!CELL.install(2) && !CELL.install(3));
        assert_eq!((CELL.get(), CELL.newest().as_deref()), (Some(&1), Some(&3)));
        let kept = CELL.share().unwrap();
        let old = CELL.commit().unwrap();
        assert_eq!((CELL.get(), CELL.newest().as_deref()), (Some(&3), Some(&3)));
        drop(old);
        assert_eq!(*kept, 1);
        assert!(CELL.commit().is_none());
    }
}

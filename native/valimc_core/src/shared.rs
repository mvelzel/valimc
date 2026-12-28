//! Tables by state id that every region installs alike: one copy of each.

use std::sync::{Arc, Mutex, PoisonError};

/// The table installed last. A region that installs the same one holds that
/// copy instead of its own.
pub struct Last<T: 'static>(Mutex<Option<Arc<[T]>>>);

impl<T: PartialEq> Last<T> {
    pub const fn new() -> Self {
        Self(Mutex::new(None))
    }

    /// `table`, as the copy installed last if they are the same.
    pub fn share(&self, table: Vec<T>) -> Arc<[T]> {
        let mut last = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match &*last {
            Some(shared) if **shared == table[..] => shared.clone(),
            _ => last.insert(table.into()).clone(),
        }
    }
}

impl<T: PartialEq> Default for Last<T> {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn equal_tables_are_one() {
        let last = Last::new();
        let first = last.share(vec![1, 2]);
        assert!(Arc::ptr_eq(&first, &last.share(vec![1, 2])));
        assert_eq!(*last.share(vec![3]), [3]);
        assert_eq!(*first, [1, 2]);
    }
}

use rustler::ResourceArc;
use std::sync::Mutex;
use yrs::{Doc, ReadTxn, Store, Transaction, TransactionAcqError, TransactionMut};

use crate::doc::DocResource;

// Every read-write transaction y_ex opens starts in `try_open` and ends in `commit`
// (clippy.toml rejects opening one anywhere else). yrs 0.28 also commits on drop and fires
// the document's observers either way, but the next yrs (y-crdt/y-crdt#795) reports a
// commit only to the reporter passed to `commit`, and reports nothing for one ended by a
// drop. Keeping both ends here leaves a single place to pass that reporter.
//
// Transactions yrs opens by itself are out of reach: `UndoManager::undo_blocking`,
// `redo_blocking` and `Doc::destroy(None)` open and commit their own.

/// Opens a read-write transaction on `doc`, tagged with `origin` if given. Fails instead of
/// blocking when another transaction holds the document.
#[allow(clippy::disallowed_methods)]
pub(crate) fn try_open<'doc>(
    doc: &'doc Doc,
    origin: Option<&[u8]>,
) -> Result<TransactionMut<'doc>, TransactionAcqError> {
    match origin {
        Some(origin) => yrs::Transact::try_transact_mut_with(doc, origin),
        None => yrs::Transact::try_transact_mut(doc),
    }
}

/// Commits `txn`, running the document's observers, and releases the document.
pub(crate) fn commit(mut txn: TransactionMut<'_>) {
    txn.commit();
}

/// An open `Yex.Doc.transaction/3`. Its document is kept so that teardown work deferred
/// while the transaction was open can be carried out on commit.
pub struct TransactionResource(
    pub Mutex<Option<TransactionMut<'static>>>,
    pub(crate) ResourceArc<DocResource>,
);

#[rustler::resource_impl]
impl rustler::Resource for TransactionResource {}

impl TransactionResource {
    /// Commits the transaction, if it has not been committed yet.
    pub fn commit(&self) {
        take_then(&self.0, commit);
    }
}

impl Drop for TransactionResource {
    /// Reached with the transaction still open when its process died before
    /// `Yex.Doc.transaction/3` committed it. No NIF environment is set here, so the
    /// observers skip sending (see `CallbackState::get`).
    fn drop(&mut self) {
        let txn = self.0.get_mut().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(txn) = txn {
            commit(txn);
        }
    }
}

/// Takes the value out of `slot`, releases the lock, then passes it to `f`. If `f` panics,
/// `slot` already holds `None`, so a transaction cannot be committed a second time by the
/// resource's destructor.
fn take_then<T>(slot: &Mutex<Option<T>>, f: impl FnOnce(T)) {
    let value = slot.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let Some(value) = value {
        f(value);
    }
}

pub enum ReadTransaction<'a, 'doc> {
    ReadOnly(&'a Transaction<'doc>),
    ReadWrite(&'a TransactionMut<'doc>),
}

/// Whether the doc holds more than `limit` items, counting every item ever inserted
/// (the sum of its state vector). O(clients), so a normal-scheduler NIF can check it
/// before doing work whose cost tracks the document. `None` means no limit.
pub fn exceeds_item_limit(txn: &impl ReadTxn, limit: Option<u64>) -> bool {
    limit.is_some_and(|limit| {
        let items: u64 = txn
            .state_vector()
            .iter()
            .map(|(_, clock)| u64::from(*clock))
            .sum();
        items > limit
    })
}

impl ReadTransaction<'_, '_> {
    pub fn exceeds_item_limit(&self, limit: Option<u64>) -> bool {
        exceeds_item_limit(self, limit)
    }
}

impl ReadTxn for ReadTransaction<'_, '_> {
    fn store(&self) -> &Store {
        match &self {
            ReadTransaction::ReadOnly(txn) => txn.store(),
            ReadTransaction::ReadWrite(txn) => txn.store(),
        }
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod tests {
    use super::take_then;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    use std::sync::Mutex;

    struct PanicOnDrop;

    impl Drop for PanicOnDrop {
        fn drop(&mut self) {
            panic!("commit failed");
        }
    }

    #[test]
    fn take_then_leaves_none_when_f_panics() {
        let slot = Mutex::new(Some(PanicOnDrop));
        let result = catch_unwind(AssertUnwindSafe(|| take_then(&slot, drop)));
        assert!(result.is_err());
        assert!(!slot.is_poisoned());
        assert!(slot.lock().unwrap().is_none());
    }
}

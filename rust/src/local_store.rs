use std::{
    collections::HashMap,
    ptr::NonNull,
    sync::{
        Arc,
        Mutex,
        MutexGuard,
    },
};

use convex::{
    OptimisticLocalStore,
    UdfPath,
};

use crate::value::{
    self,
    FfiValue,
};

/// One query the client has a result for.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiQueryEntry {
    pub args: HashMap<String, FfiValue>,
    /// The query's result, or `None` if it failed.
    pub value: Option<FfiValue>,
}

/// The query results an optimistic update can read and change.
///
/// It works only while the update is being applied. After that, reads find
/// nothing and writes do nothing, so holding on to it is harmless.
#[derive(uniffi::Object)]
pub struct FfiLocalStore {
    store: Mutex<Option<StorePointer>>,
}

/// A pointer to the store an update is being applied to.
struct StorePointer(NonNull<OptimisticLocalStore<'static>>);

// SAFETY: The pointer is only followed while holding the mutex around it, so
// one thread at a time uses the store, as with `&mut OptimisticLocalStore`,
// which is `Send`.
unsafe impl Send for StorePointer {}

/// Calls `apply` with a store for Swift that works until `apply` returns.
pub(crate) fn with_scoped_store<T>(
    store: &mut OptimisticLocalStore<'_>,
    apply: impl FnOnce(Arc<FfiLocalStore>) -> T,
) -> T {
    /// Clears the pointer when `apply` is done, even if it panics.
    struct Invalidate(Arc<FfiLocalStore>);
    impl Drop for Invalidate {
        fn drop(&mut self) {
            *self.0.lock() = None;
        }
    }

    // The store's lifetime is erased here. `Invalidate` clears the pointer
    // before the borrow of `store` ends, and it waits for the mutex, so no
    // call is still using the pointer by then.
    let pointer = StorePointer(NonNull::from(store).cast());
    let scoped = Invalidate(Arc::new(FfiLocalStore {
        store: Mutex::new(Some(pointer)),
    }));
    apply(scoped.0.clone())
}

impl FfiLocalStore {
    fn lock(&self) -> MutexGuard<'_, Option<StorePointer>> {
        self.store
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Calls `f` with the store, if the update is still being applied.
    fn with_store<T>(&self, f: impl FnOnce(&mut OptimisticLocalStore<'_>) -> T) -> Option<T> {
        let mut guard = self.lock();
        let pointer = guard.as_mut()?;
        // SAFETY: The pointer came from a `&mut OptimisticLocalStore` whose
        // borrow lasts until `with_scoped_store` clears it, which it can't do
        // while this call holds the mutex. Nothing else uses the store in the
        // meantime: the code that lent it is waiting for the update to
        // return. `f` can't keep a reference to the store, since it has to
        // accept any lifetime.
        Some(f(unsafe { pointer.0.as_mut() }))
    }
}

#[uniffi::export]
impl FfiLocalStore {
    /// Returns the result of the query `name` called with `args`, or `None`
    /// if the client has no result for it, or the query failed.
    pub fn get_query(&self, name: String, args: HashMap<String, FfiValue>) -> Option<FfiValue> {
        let udf_path: UdfPath = name.parse().ok()?;
        let args = value::args(args);
        self.with_store(|store| store.get_query(&udf_path, &args).map(FfiValue::from))?
    }

    /// Returns every query `name` the client has a result for.
    pub fn get_all_queries(&self, name: String) -> Vec<FfiQueryEntry> {
        let Ok(udf_path) = name.parse::<UdfPath>() else {
            return vec![];
        };
        self.with_store(|store| {
            store
                .get_all_queries(&udf_path)
                .into_iter()
                .map(|(args, value)| FfiQueryEntry {
                    args: value::ffi_args(args),
                    value: value.map(FfiValue::from),
                })
                .collect()
        })
        .unwrap_or_default()
    }

    /// Sets the result of the query `name` called with `args`. With `None`,
    /// the query looks like it's still loading.
    pub fn set_query(&self, name: String, args: HashMap<String, FfiValue>, value: Option<FfiValue>) {
        let Ok(udf_path) = name.parse::<UdfPath>() else {
            return;
        };
        let args = value::args(args);
        self.with_store(|store| store.set_query(&udf_path, &args, value.map(Into::into)));
    }
}

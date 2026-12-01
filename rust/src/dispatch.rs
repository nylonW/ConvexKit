//! Delivers query results to the listener, for every subscription at once.
//!
//! One task owns all subscriptions. It takes each consistent set of query
//! results from the Convex client and tells the listener, in a single call,
//! which subscriptions changed. So the listener never sees two queries from
//! different points in time, which matters when an optimistic update changes
//! several of them.

use std::{
    collections::{
        BTreeMap,
        HashMap,
    },
    sync::Arc,
};

use convex::{
    ConvexClient,
    FunctionResult,
    QueryResults,
    QuerySetSubscription,
    QuerySubscription,
    SubscriberId,
    Value,
};
use futures::{
    FutureExt,
    StreamExt,
};
use tokio::sync::{
    mpsc,
    oneshot,
};

use crate::{
    FfiError,
    FfiQueryListener,
    FfiQueryState,
    FfiQueryUpdate,
};

pub(crate) enum Command {
    Subscribe {
        subscription_id: u64,
        name: String,
        args: BTreeMap<String, Value>,
    },
    Unsubscribe {
        subscription_id: u64,
    },
    /// Answered once the listener has been told about every set of query
    /// results the Convex client has produced so far.
    Flush(oneshot::Sender<()>),
}

struct Subscription {
    /// Keeps the query subscribed. Dropping it unsubscribes.
    subscription: QuerySubscription,
    /// The result the listener was last told about.
    delivered: Option<FunctionResult>,
}

struct Dispatcher {
    client: ConvexClient,
    listener: Arc<dyn FfiQueryListener>,
    subscriptions: HashMap<u64, Subscription>,
    subscription_ids: HashMap<SubscriberId, u64>,
}

pub(crate) async fn run(
    client: ConvexClient,
    mut commands: mpsc::UnboundedReceiver<Command>,
    listener: Arc<dyn FfiQueryListener>,
) {
    let mut query_results = client.watch_all();
    let mut dispatcher = Dispatcher {
        client,
        listener,
        subscriptions: HashMap::new(),
        subscription_ids: HashMap::new(),
    };
    loop {
        tokio::select! {
            // Commands first, so a subscription is known before results that
            // include it are handled.
            biased;
            command = commands.recv() => match command {
                Some(Command::Subscribe { subscription_id, name, args }) => {
                    dispatcher.subscribe(subscription_id, name, args).await;
                },
                Some(Command::Unsubscribe { subscription_id }) => {
                    dispatcher.unsubscribe(subscription_id);
                },
                Some(Command::Flush(done)) => {
                    if let Some(Some(results)) = query_results.next().now_or_never() {
                        let results = latest(results, &mut query_results);
                        dispatcher.deliver(&results);
                    }
                    let _ = done.send(());
                },
                // The client was dropped.
                None => return,
            },
            Some(results) = query_results.next() => {
                let results = latest(results, &mut query_results);
                dispatcher.deliver(&results);
            },
        }
    }
}

/// Skips to the newest results that are waiting, so older ones are never
/// delivered after newer ones.
fn latest(mut results: QueryResults, query_results: &mut QuerySetSubscription) -> QueryResults {
    while let Some(Some(newer)) = query_results.next().now_or_never() {
        results = newer;
    }
    results
}

impl Dispatcher {
    async fn subscribe(&mut self, subscription_id: u64, name: String, args: BTreeMap<String, Value>) {
        self.unsubscribe(subscription_id);
        let mut subscription = match self.client.subscribe(&name, args).await {
            Ok(subscription) => subscription,
            Err(error) => {
                self.listener.on_update(vec![FfiQueryUpdate {
                    subscription_id,
                    state: FfiQueryState::Failed {
                        error: FfiError::client(error),
                    },
                }]);
                return;
            },
        };
        // The result the query already has, if any. Later results arrive with
        // everyone else's, in `deliver`, and they're never older than this.
        let delivered = subscription.next().now_or_never().flatten();
        if let Some(result) = &delivered {
            self.listener.on_update(vec![FfiQueryUpdate {
                subscription_id,
                state: Some(result).into(),
            }]);
        }
        self.subscription_ids
            .insert(*subscription.id(), subscription_id);
        self.subscriptions.insert(
            subscription_id,
            Subscription {
                subscription,
                delivered,
            },
        );
    }

    fn unsubscribe(&mut self, subscription_id: u64) {
        if let Some(subscription) = self.subscriptions.remove(&subscription_id) {
            self.subscription_ids
                .remove(subscription.subscription.id());
        }
    }

    fn deliver(&mut self, results: &QueryResults) {
        let mut updates = Vec::new();
        // Subscriptions newer than these results aren't in them, and keep
        // the state they have.
        for (subscriber_id, result) in results.iter() {
            let Some(subscription_id) = self.subscription_ids.get(subscriber_id) else {
                continue;
            };
            let Some(subscription) = self.subscriptions.get_mut(subscription_id) else {
                continue;
            };
            if subscription.delivered.as_ref() == result {
                continue;
            }
            subscription.delivered = result.cloned();
            updates.push(FfiQueryUpdate {
                subscription_id: *subscription_id,
                state: result.into(),
            });
        }
        if !updates.is_empty() {
            self.listener.on_update(updates);
        }
    }
}

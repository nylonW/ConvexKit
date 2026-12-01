//! The Rust core of ConvexKit.
//!
//! This wraps the Convex Rust client in types UniFFI can expose to Swift. The
//! Swift package builds its API on top of them, so nothing here is meant to be
//! used by apps directly.
//!
//! Values cross the boundary as [`FfiValue`] trees, not JSON text, so 64-bit
//! integers, special floats and bytes arrive exactly as they are.

mod dispatch;
mod local_store;
mod value;

use std::{
    collections::HashMap,
    sync::{
        Arc,
        Mutex,
    },
};

use convex::{
    AuthTokenFetcher,
    AuthenticationToken,
    ConnectionStatus,
    ConvexClient,
    ConvexClientBuilder,
    FunctionResult,
    OptimisticLocalStore,
};
use tokio::{
    runtime::{
        Handle,
        Runtime,
    },
    sync::{
        mpsc,
        oneshot,
    },
};

use crate::dispatch::Command;
pub use crate::{
    local_store::{
        FfiLocalStore,
        FfiQueryEntry,
    },
    value::FfiValue,
};

uniffi::setup_scaffolding!();

/// Why a call to a Convex function, or to the client, failed.
#[derive(Debug, Clone, PartialEq, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    /// The function threw a `ConvexError`, which carries data for the client.
    #[error("{message}")]
    Application { message: String, data: FfiValue },
    /// The function failed in any other way.
    #[error("{message}")]
    Server { message: String },
    /// The client couldn't make the call.
    #[error("{message}")]
    Client { message: String },
}

impl FfiError {
    fn client(error: impl std::fmt::Display) -> Self {
        Self::Client {
            message: error.to_string(),
        }
    }
}

fn function_result(result: FunctionResult) -> Result<FfiValue, FfiError> {
    match result {
        FunctionResult::Value(value) => Ok(value.into()),
        FunctionResult::ErrorMessage(message) => Err(FfiError::Server { message }),
        FunctionResult::ConvexError(error) => Err(FfiError::Application {
            message: error.message,
            data: error.data.into(),
        }),
    }
}

/// What the client currently knows about the result of a subscribed query.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum FfiQueryState {
    /// No result yet.
    Loading,
    Value { value: FfiValue },
    Failed { error: FfiError },
}

impl From<Option<&FunctionResult>> for FfiQueryState {
    fn from(result: Option<&FunctionResult>) -> Self {
        match result {
            None => Self::Loading,
            Some(result) => match function_result(result.clone()) {
                Ok(value) => Self::Value { value },
                Err(error) => Self::Failed { error },
            },
        }
    }
}

/// The new state of one subscription.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FfiQueryUpdate {
    pub subscription_id: u64,
    pub state: FfiQueryState,
}

/// Receives the results of subscribed queries.
#[uniffi::export(with_foreign)]
pub trait FfiQueryListener: Send + Sync {
    /// Called with every subscription whose state changed in one step.
    ///
    /// The states in one call are consistent with each other: they come from
    /// the same server timestamp, with the same optimistic updates applied.
    /// Calls arrive in order, on a thread of the client's runtime, so this
    /// must return quickly.
    fn on_update(&self, updates: Vec<FfiQueryUpdate>);
}

/// Detailed status of the WebSocket connection reported across FFI.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FfiConnectionStatus {
    pub is_websocket_connected: bool,
    pub connection_retries: u32,
    pub has_ever_connected: bool,
    pub is_paused: bool,
}

impl From<ConnectionStatus> for FfiConnectionStatus {
    fn from(status: ConnectionStatus) -> Self {
        Self {
            is_websocket_connected: status.is_connected,
            connection_retries: status.connection_retries,
            has_ever_connected: status.has_ever_connected,
            is_paused: status.is_paused,
        }
    }
}

/// Receives changes to the state of the WebSocket connection.
#[uniffi::export(with_foreign)]
pub trait FfiConnectionListener: Send + Sync {
    fn on_state_change(&self, status: FfiConnectionStatus);
}

/// The optimistic update of one mutation.
#[uniffi::export(with_foreign)]
pub trait FfiOptimisticUpdate: Send + Sync {
    /// Called when the mutation is requested, and again each time the server
    /// sends new query results before the mutation completes.
    ///
    /// `store` only works during the call. It runs on a thread of the
    /// client's runtime, so it must return quickly and must not call back
    /// into the client.
    ///
    /// Returns whether to keep the changes it made to `store`. When it
    /// returns false, they're all taken back.
    fn apply(&self, store: Arc<FfiLocalStore>) -> bool;
}

/// Supplies the auth token to connect with.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait FfiAuthTokenProvider: Send + Sync {
    /// Returns the ID token to authenticate with, or `None` to sign out.
    ///
    /// `force_refresh` is true when the client reconnects, since the token it
    /// had may have expired in the meantime.
    async fn fetch_token(&self, force_refresh: bool) -> Result<Option<String>, FfiError>;
}

/// A connection to one Convex deployment.
#[derive(uniffi::Object)]
pub struct FfiClient {
    client: ConvexClient,
    commands: mpsc::UnboundedSender<Command>,
    handle: Handle,
    runtime: Mutex<Option<Runtime>>,
}

impl Drop for FfiClient {
    fn drop(&mut self) {
        // Dropping a runtime blocks, which panics on one of its own threads.
        let runtime = self
            .runtime
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
        if let Some(runtime) = runtime {
            runtime.shutdown_background();
        }
    }
}

impl FfiClient {
    /// Runs `future` on the client's runtime, which the Convex client needs
    /// for its timers and sockets.
    async fn run<T: Send + 'static>(
        &self,
        future: impl std::future::Future<Output = Result<T, FfiError>> + Send + 'static,
    ) -> Result<T, FfiError> {
        self.handle
            .spawn(future)
            .await
            .map_err(|_| FfiError::client("The Convex client was shut down"))?
    }
}

#[uniffi::export]
impl FfiClient {
    /// Starts connecting to the deployment at `deployment_url`.
    ///
    /// The connection is made in the background, and is made again whenever
    /// it's lost. This only fails if the URL is invalid.
    #[uniffi::constructor]
    pub fn new(
        deployment_url: String,
        client_id: String,
        query_listener: Arc<dyn FfiQueryListener>,
        connection_listener: Arc<dyn FfiConnectionListener>,
    ) -> Result<Arc<Self>, FfiError> {
        // rustls needs to be told which cryptography to use. This fails if
        // the app already chose, which is fine.
        #[cfg(not(target_vendor = "apple"))]
        let _ = rustls::crypto::ring::default_provider().install_default();

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("convexkit")
            .enable_all()
            .build()
            .map_err(FfiError::client)?;

        let (status_sender, mut status_receiver) = mpsc::channel(64);
        let client = runtime
            .block_on(
                ConvexClientBuilder::new(&deployment_url)
                    .with_client_id(&client_id)
                    .with_on_connection_status(status_sender)
                    .build(),
            )
            .map_err(FfiError::client)?;

        runtime.spawn(async move {
            while let Some(status) = status_receiver.recv().await {
                connection_listener.on_state_change(status.into());
            }
        });

        let (commands, command_receiver) = mpsc::unbounded_channel();
        runtime.spawn(dispatch::run(
            client.clone(),
            command_receiver,
            query_listener,
        ));

        Ok(Arc::new(Self {
            client,
            commands,
            handle: runtime.handle().clone(),
            runtime: Mutex::new(Some(runtime)),
        }))
    }

    /// Subscribes to the query `name` called with `args`.
    ///
    /// The caller picks `subscription_id`, which must be unique among the
    /// client's subscriptions. The query listener receives the query's state
    /// under that ID whenever it changes, starting with its first result.
    pub fn subscribe(&self, subscription_id: u64, name: String, args: HashMap<String, FfiValue>) {
        let _ = self.commands.send(Command::Subscribe {
            subscription_id,
            name,
            args: value::args(args),
        });
    }

    /// Ends a subscription. The listener gets no more updates for it.
    pub fn unsubscribe(&self, subscription_id: u64) {
        let _ = self.commands.send(Command::Unsubscribe { subscription_id });
    }

    /// Fetches the result of the query `name` called with `args` once.
    pub async fn query(
        &self,
        name: String,
        args: HashMap<String, FfiValue>,
    ) -> Result<FfiValue, FfiError> {
        let mut client = self.client.clone();
        self.run(async move {
            let result = client
                .query(&name, value::args(args))
                .await
                .map_err(FfiError::client)?;
            function_result(result)
        })
        .await
    }

    /// Runs the mutation `name` with `args`.
    ///
    /// This completes once the mutation has run and the query listener has
    /// been given the results that reflect its write. With an
    /// `optimistic_update`, query results change right away, until then.
    pub async fn mutation(
        &self,
        name: String,
        args: HashMap<String, FfiValue>,
        optimistic_update: Option<Arc<dyn FfiOptimisticUpdate>>,
    ) -> Result<FfiValue, FfiError> {
        let mut client = self.client.clone();
        let commands = self.commands.clone();
        self.run(async move {
            let args = value::args(args);
            let result = match optimistic_update {
                Some(update) => {
                    client
                        .mutation_with_optimistic_update(
                            &name,
                            args,
                            move |store: &mut OptimisticLocalStore<'_>| {
                                let _ = store.transaction(|store| {
                                    local_store::with_scoped_store(store, |store| {
                                        update.apply(store)
                                    })
                                    .then_some(())
                                    .ok_or(())
                                });
                            },
                        )
                        .await
                },
                None => client.mutation(&name, args).await,
            };
            // The Convex client has sent out the query results that reflect
            // the mutation, or the ones without its failed update. Have the
            // listener told before the caller is, so the caller finds them.
            let (done, flushed) = oneshot::channel();
            if commands.send(Command::Flush(done)).is_ok() {
                let _ = flushed.await;
            }
            function_result(result.map_err(FfiError::client)?)
        })
        .await
    }

    /// Runs the action `name` with `args`.
    pub async fn action(
        &self,
        name: String,
        args: HashMap<String, FfiValue>,
    ) -> Result<FfiValue, FfiError> {
        let mut client = self.client.clone();
        self.run(async move {
            let result = client
                .action(&name, value::args(args))
                .await
                .map_err(FfiError::client)?;
            function_result(result)
        })
        .await
    }

    /// Forces an immediate WebSocket reconnect (cancelling any backoff delay).
    pub fn reconnect(&self, reason: String) {
        self.client.reconnect(reason);
    }

    /// Closes the WebSocket and pauses reconnect attempts until [`resume`](Self::resume).
    pub fn pause(&self) {
        self.client.pause();
    }

    /// Resumes the WebSocket connection after [`pause`](Self::pause).
    pub fn resume(&self) {
        self.client.resume();
    }

    /// Authenticates with a fixed ID token, or signs out with `None`.
    ///
    /// The same token is sent again after a reconnect, even if it has expired
    /// by then. Use [`set_auth_provider`](Self::set_auth_provider) to refresh
    /// it.
    pub async fn set_auth(&self, token: Option<String>) {
        let mut client = self.client.clone();
        let _ = self
            .run(async move {
                client.set_auth(token).await;
                Ok(())
            })
            .await;
    }

    /// Authenticates with tokens from `provider`, or signs out with `None`.
    ///
    /// The provider is asked for a token now, and again on every reconnect.
    pub async fn set_auth_provider(&self, provider: Option<Arc<dyn FfiAuthTokenProvider>>) {
        let mut client = self.client.clone();
        let _ = self
            .run(async move {
                let fetcher = provider.map(|provider| -> AuthTokenFetcher {
                    Box::new(move |force_refresh| {
                        let provider = provider.clone();
                        Box::pin(async move {
                            match provider.fetch_token(force_refresh).await {
                                Ok(Some(token)) => Ok(AuthenticationToken::User(token)),
                                Ok(None) => Ok(AuthenticationToken::None),
                                Err(error) => Err(anyhow::Error::new(error)),
                            }
                        })
                    })
                });
                client.set_auth_callback(fetcher).await;
                Ok(())
            })
            .await;
    }
}

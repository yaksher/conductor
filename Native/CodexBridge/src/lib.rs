//! One independent in-memory app-server connection per transport.
mod ffi;

use codex_app_server::in_process::{InProcessClientHandle, InProcessServerEvent, conductor_start};
use codex_app_server_protocol::{
    ClientRequest, JSONRPCError, JSONRPCErrorError, JSONRPCMessage as Message, JSONRPCResponse,
};
use futures::FutureExt;
use futures::stream::{FuturesUnordered, StreamExt};
use std::ffi::CStr;
use std::io::{Error, Result};
use std::path::PathBuf;
use std::sync::{Mutex, mpsc as sync};
use std::time::Duration;
use tokio::sync::{mpsc, watch};

const CHANNEL: usize = 256;
type Frame = Vec<u8>;

pub struct Engine {
    input: mpsc::Sender<Frame>,
    output: Mutex<sync::Receiver<Frame>>,
    closed: watch::Sender<bool>,
}

impl Engine {
    fn start(exit: ffi::ExitGuard) -> std::result::Result<Self, String> {
        // A library must never mutate the host's process-wide environment.
        // Reject credential and endpoint overrides removed by StdioServer.
        for key in [
            "OPENAI_API_KEY",
            "CODEX_API_KEY",
            "AZURE_OPENAI_API_KEY",
            "OPENAI_BASE_URL",
            "CODEX_ACCESS_TOKEN",
            "OPENAI_FEDERATION_RULE_ID",
            "OPENAI_IDENTITY_TOKEN_FILE",
            "OPENAI_WORKLOAD_IDENTITY_CONTEXT",
        ] {
            if std::env::var_os(key).is_some() {
                return Err("credential environment override".into());
            }
        }
        let (input, mut rx) = mpsc::channel(CHANNEL);
        let (tx, output) = sync::sync_channel(CHANNEL);
        let (closed, mut stop) = watch::channel(false);
        static RUNTIME: std::sync::LazyLock<Result<tokio::runtime::Runtime>> =
            std::sync::LazyLock::new(|| {
                tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(4)
                    .thread_name("codex-engine")
                    .thread_stack_size(16 << 20)
                    .enable_all()
                    .build()
            });
        let runtime = RUNTIME.as_ref().map_err(ToString::to_string)?;
        runtime.spawn(async move {
            let _exit = exit;
            // Startup returns the handle immediately after spawning upstream.
            // Own it outside the cancellable initialize RPC so even a close
            // during the handshake goes through shutdown.
            let (mut client, request) = tokio::select! {
                _ = stop.changed() => return,
                result = Box::pin(connect(&mut rx, &tx)) => match result {
                    Ok(pair) => pair,
                    Err(_) => return,
                },
            };
            tokio::select! {
                _ = stop.changed() => {},
                _ = async {
                    emit(&tx, reply(client.sender(), request).await?)?;
                    serve(&mut client, &mut rx, &tx).await
                } => {},
            }
            // Wake the reader before waiting for upstream cleanup.
            drop(tx);
            drop(rx);
            let _ = client.shutdown().await;
        });
        Ok(Self {
            input,
            output: Mutex::new(output),
            closed,
        })
    }

    pub fn send(&self, frame: &[u8]) -> std::result::Result<(), String> {
        if *self.closed.borrow() {
            return Err("closed".into());
        }
        self.input.try_send(frame.to_vec()).map_err(|e| match e {
            mpsc::error::TrySendError::Full(_) => "full".into(),
            mpsc::error::TrySendError::Closed(_) => "closed".into(),
        })
    }

    pub fn recv(&self, timeout: Duration) -> std::result::Result<Option<Frame>, String> {
        let output = self.output.lock().map_err(|_| "closed")?;
        if *self.closed.borrow() {
            return Err("closed".into());
        }
        match output.recv_timeout(timeout) {
            Ok(frame) => Ok(Some(frame)),
            Err(sync::RecvTimeoutError::Timeout) => Ok(None),
            Err(sync::RecvTimeoutError::Disconnected) => Err("closed".into()),
        }
    }

    pub fn shutdown(&self) {
        self.closed.send_replace(true);
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn helper_path() -> Result<PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    // SAFETY: dladdr fills info for an address in this resident image. Its
    // name is owned by dyld and copied immediately while this call is active.
    unsafe {
        let mut info = std::mem::MaybeUninit::uninit();
        if libc::dladdr(helper_path as *const () as _, info.as_mut_ptr()) == 0 {
            return Err(Error::other("missing library image"));
        }
        let name = info.assume_init().dli_fname;
        if name.is_null() {
            return Err(Error::other("missing image path"));
        }
        let path = PathBuf::from(std::ffi::OsStr::from_bytes(CStr::from_ptr(name).to_bytes()));
        let helper = path
            .canonicalize()?
            .with_file_name("conductor-codex-helper");
        if !helper.symlink_metadata()?.is_file() {
            return Err(Error::other("invalid sandbox helper"));
        }
        Ok(helper)
    }
}

fn emit(tx: &sync::SyncSender<Frame>, frame: Frame) -> Result<()> {
    // Overflow is loss of transport. Never silently discard an approval or delta.
    tx.try_send(frame)
        .map_err(|_| Error::other("reader unavailable"))
}

async fn connect(
    rx: &mut mpsc::Receiver<Frame>,
    tx: &sync::SyncSender<Frame>,
) -> Result<(InProcessClientHandle, ClientRequest)> {
    let first = rx.recv().await.ok_or_else(|| Error::other("closed"))?;
    // The private initialization envelope carries session-local settings.
    // Remove them before passing the real initialize message to upstream.
    let mut frame: serde_json::Value = serde_json::from_slice(&first)?;
    let overrides = match frame.as_object_mut().and_then(|v| v.remove("conductorOverrides")) {
        Some(values) => serde_json::from_value(values)?,
        None => Vec::new(),
    };
    let request: ClientRequest = serde_json::from_value(frame)?;
    let ClientRequest::Initialize { params, .. } = &request else {
        return Err(Error::other("initialize required"));
    };
    let client = match conductor_start(params.clone(), helper_path()?, overrides).await {
        Ok(client) => client,
        Err(e) if e.kind() == std::io::ErrorKind::Unsupported => {
            emit(
                tx,
                serde_json::to_vec(&JSONRPCError {
                    id: request.id().clone(),
                    error: JSONRPCErrorError {
                        code: -32600,
                        message: e.to_string(),
                        data: None,
                    },
                })?,
            )?;
            return Err(e);
        }
        Err(e) => return Err(e),
    };
    Ok((client, request))
}

async fn reply(
    sender: codex_app_server::in_process::InProcessClientSender,
    request: ClientRequest,
) -> Result<Frame> {
    let id = request.id().clone();
    // An I/O failure is ambiguous. Only the protocol result may reject a call.
    Ok(match sender.request(request).await? {
        Ok(result) => serde_json::to_vec(&JSONRPCResponse { id, result })?,
        Err(error) => serde_json::to_vec(&JSONRPCError { id, error })?,
    })
}

async fn serve(
    client: &mut InProcessClientHandle,
    rx: &mut mpsc::Receiver<Frame>,
    tx: &sync::SyncSender<Frame>,
) -> Result<()> {
    let mut replies = FuturesUnordered::new();
    loop {
        // Poll newly queued requests before taking further input. Their response
        // futures stay live while the caller replies to approvals or steers.
        tokio::select! {
            Some(frame) = replies.next(), if !replies.is_empty() => emit(tx, frame?)?,
            event = client.next_event() => match event {
                Some(InProcessServerEvent::ServerRequest(request)) => emit(tx, serde_json::to_vec(&request)?)?,
                Some(InProcessServerEvent::ServerNotification(event)) => emit(tx, serde_json::to_vec(&event)?)?,
                _ => return Err(Error::other("event stream interrupted")),
            },
            input = rx.recv() => {
                let Some(frame) = input else { return Ok(()) };
                match serde_json::from_slice::<Message>(&frame)? {
                    Message::Request(r) => {
                        let id = r.id.clone();
                        if matches!(r.method.as_str(), "environment/add" | "thread/environment/attach") {
                            emit(tx, serde_json::to_vec(&JSONRPCError {
                                id, error: JSONRPCErrorError { code: -32600,
                                    message: "Conductor requires local execution".into(), data: None }
                            })?)?;
                            continue;
                        }
                        match ClientRequest::try_from(r) {
                            Ok(request) => {
                                // Enqueue immediately in wire order, then let select!
                                // fairly multiplex pending replies, events and input.
                                let mut pending = Box::pin(reply(client.sender(), request));
                                match pending.as_mut().now_or_never() {
                                    Some(response) => emit(tx, response?)?,
                                    None => replies.push(pending),
                                }
                            }
                            Err(e) => emit(tx, serde_json::to_vec(&JSONRPCError {
                                id, error: JSONRPCErrorError { code: -32600, message: e.to_string(), data: None }
                            })?)?,
                        }
                    }
                    Message::Notification(_) => client.notify(serde_json::from_slice(&frame)?)?,
                    Message::Response(r) => client.respond_to_server_request(r.id, r.result)?,
                    Message::Error(e) => client.fail_server_request(e.id, e.error)?,
                }
            }
        }
    }
}

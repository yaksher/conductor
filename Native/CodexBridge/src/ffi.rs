//! C ABI for a process-resident library. The engine owns the asynchronous
//! queues and runtime. The registry lock never spans a call into the engine.
use crate::Engine;
use std::collections::{HashMap, HashSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Condvar, LazyLock, Mutex, TryLockError};
use std::time::Duration;

const OK: i32 = 0;
const AGAIN: i32 = 1;
const TOO_SMALL: i32 = 2;
const CLOSED: i32 = -1;
const INVALID: i32 = -2;
const INTERNAL: i32 = -3;
const MAX_FRAME: usize = 64 * 1024 * 1024;

struct Connection {
    engine: Engine,
    // Only the reader touches this slot. An undersized read must not reorder
    // frames or require ownership of a Rust allocation in the caller.
    pending: Mutex<Option<Vec<u8>>>,
}

#[derive(Default)]
struct Registry {
    last: u64,
    running: HashSet<u64>,
    connections: HashMap<u64, Arc<Connection>>,
}

static REGISTRY: LazyLock<Mutex<Registry>> = LazyLock::new(Mutex::default);

static EXITED: Condvar = Condvar::new();

// Owned by the runtime task, independent of the public connection. Closing
// without waiting leaves no tombstone once upstream cleanup finishes.
pub(crate) struct ExitGuard(u64);

impl Drop for ExitGuard {
    fn drop(&mut self) {
        REGISTRY.lock().unwrap().running.remove(&self.0);
        EXITED.notify_all();
    }
}

fn connection(handle: u64) -> Option<Arc<Connection>> {
    REGISTRY.lock().unwrap().connections.get(&handle).cloned()
}

fn boundary<T>(failure: T, call: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(call)).unwrap_or_else(|payload| {
        // A user-defined panic payload could itself panic on drop.
        std::mem::forget(payload);
        failure
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn conductor_codex_open() -> u64 {
    boundary(0, || {
        let id = {
            let mut registry = REGISTRY.lock().unwrap();
            let Some(id) = registry.last.checked_add(1) else {
                return 0;
            };
            registry.last = id;
            registry.running.insert(id);
            id
        };
        let Ok(engine) = Engine::start(ExitGuard(id)) else {
            return 0;
        };
        let connection = Arc::new(Connection {
            engine,
            pending: Mutex::new(None),
        });
        REGISTRY.lock().unwrap().connections.insert(id, connection);
        id
    })
}

/// # Safety
/// `bytes` must be readable and stable for `len` bytes throughout the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conductor_codex_send(handle: u64, bytes: *const u8, len: usize) -> i32 {
    boundary(INTERNAL, || {
        if bytes.is_null() || len == 0 || len > MAX_FRAME + 1 {
            return INVALID;
        }
        let Some(connection) = connection(handle) else {
            return CLOSED;
        };
        // SAFETY: caller guarantees the lifetime and extent, length bounded above.
        let frame = unsafe { std::slice::from_raw_parts(bytes, len) };
        let frame = frame.strip_suffix(b"\n").unwrap_or(frame);
        if frame.is_empty()
            || frame.len() > MAX_FRAME
            || frame.contains(&b'\n')
            || std::str::from_utf8(frame).is_err()
        {
            return INVALID;
        }
        match connection.engine.send(frame) {
            Ok(()) => OK,
            Err(error) if error == "full" => AGAIN,
            Err(_) => INTERNAL,
        }
    })
}

/// # Safety
/// `length` must point to an aligned writable usize. `buffer` must be writable
/// for `capacity` bytes unless zero. Both regions must be exclusive and disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conductor_codex_recv(
    handle: u64,
    buffer: *mut u8,
    capacity: usize,
    length: *mut usize,
    timeout_ms: u32,
) -> i32 {
    boundary(INTERNAL, || {
        if length.is_null() || !length.is_aligned() || (capacity != 0 && buffer.is_null()) {
            return INVALID;
        }
        // SAFETY: writable per caller contract.
        unsafe { length.write(0) };
        let Some(connection) = connection(handle) else {
            return CLOSED;
        };
        let mut pending = match connection.pending.try_lock() {
            Ok(slot) => slot,
            Err(TryLockError::WouldBlock) => return INVALID,
            Err(TryLockError::Poisoned(_)) => return INTERNAL,
        };
        if pending.is_none() {
            match connection
                .engine
                .recv(Duration::from_millis(timeout_ms.into()))
            {
                Ok(Some(frame)) => *pending = Some(frame),
                Ok(None) => return AGAIN,
                Err(_) => return CLOSED,
            }
        }
        let frame = pending.as_ref().unwrap();
        if frame.is_empty() || frame.len() > MAX_FRAME {
            return INTERNAL;
        }
        // SAFETY: caller owns both destinations, capacity checked before copy.
        unsafe { length.write(frame.len()) };
        if capacity < frame.len() {
            return TOO_SMALL;
        }
        unsafe { std::ptr::copy_nonoverlapping(frame.as_ptr(), buffer, frame.len()) };
        *pending = None;
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn conductor_codex_close(handle: u64) -> i32 {
    boundary(INTERNAL, || {
        let connection = REGISTRY.lock().unwrap().connections.remove(&handle);
        let Some(connection) = connection else {
            return CLOSED;
        };
        connection.engine.shutdown();
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn conductor_codex_abi_version() -> u32 {
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn conductor_codex_wait_for_exit(handle: u64, timeout_ms: u32) -> i32 {
    boundary(INTERNAL, || {
        let registry = REGISTRY.lock().unwrap();
        if handle == 0 || handle > registry.last || registry.connections.contains_key(&handle) {
            return INVALID;
        }
        let (registry, _) = EXITED
            .wait_timeout_while(registry, Duration::from_millis(timeout_ms.into()), |r| {
                r.running.contains(&handle)
            })
            .unwrap();
        if registry.running.contains(&handle) {
            AGAIN
        } else {
            OK
        }
    })
}

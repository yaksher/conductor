//! Standalone ABI tests with no upstream dependencies or credentials.
//! rustc --edition=2024 -O --test tests/ffi.rs -o /tmp/check-ffi && /tmp/check-ffi --nocapture

#[path = "../src/ffi.rs"]
mod ffi;
use ffi::*;
use std::collections::VecDeque;
use std::ptr::{null, null_mut};
use std::sync::{Condvar, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Default)]
struct State {
    replies: VecDeque<Vec<u8>>,
    closed: bool,
    reading: bool,
}

#[derive(Default)]
struct Engine {
    exit: Mutex<Option<ExitGuard>>,
    state: Mutex<State>,
    changed: Condvar,
}

impl Engine {
    fn start(exit: ExitGuard) -> Result<Self, String> {
        Ok(Self {
            exit: Mutex::new(Some(exit)),
            ..Self::default()
        })
    }

    fn send(&self, frame: &[u8]) -> Result<(), String> {
        assert_ne!(frame, b"panic");
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return Err("closed".into());
        }
        if state.replies.len() >= 4 {
            return Err("full".into());
        }
        match frame {
            b"hold-exit" => {
                *HELD.lock().unwrap() = self.exit.lock().unwrap().take();
                return Ok(());
            }
            b"turn/start" => return Ok(()), // outstanding until interrupted
            b"turn/interrupt" | b"wait-for-reader" => {
                let (guard, _) = self
                    .changed
                    .wait_timeout_while(state, Duration::from_secs(2), |s| !s.reading && !s.closed)
                    .unwrap();
                state = guard;
                if !state.reading {
                    return Err("reader timeout".into());
                }
                if frame == b"wait-for-reader" {
                    return Ok(());
                }
            }
            _ => {}
        }
        state.replies.push_back(frame.to_vec());
        self.changed.notify_all();
        Ok(())
    }

    fn recv(&self, timeout: Duration) -> Result<Option<Vec<u8>>, String> {
        let mut state = self.state.lock().unwrap();
        state.reading = true;
        self.changed.notify_all();
        let (mut state, _) = self
            .changed
            .wait_timeout_while(state, timeout, |s| !s.closed && s.replies.is_empty())
            .unwrap();
        state.reading = false;
        if state.closed {
            return Err("closed".into());
        }
        Ok(state.replies.pop_front())
    }

    fn shutdown(&self) {
        self.state.lock().unwrap().closed = true;
        self.changed.notify_all();
    }
}

static HELD: Mutex<Option<ExitGuard>> = Mutex::new(None);

#[test]
fn retirement_outlives_close_and_allows_repeated_waits() {
    assert_eq!(conductor_codex_wait_for_exit(0, 0), -2);
    let h = open();
    assert_eq!(conductor_codex_wait_for_exit(h, 0), -2);
    // Hold the runtime task alive independently of the public connection.
    assert_eq!(send(h, b"hold-exit"), 0);
    let exit = HELD.lock().unwrap().take().unwrap();
    assert_eq!(conductor_codex_close(h), 0);
    assert_eq!(send(h, b"closed"), -1);
    assert_eq!(conductor_codex_wait_for_exit(h, 0), 1);
    assert_eq!(conductor_codex_wait_for_exit(h, 5), 1);
    let waiter = thread::spawn(move || conductor_codex_wait_for_exit(h, 5000));
    let other = open();
    assert_eq!(conductor_codex_close(other), 0);
    assert_eq!(conductor_codex_wait_for_exit(other, 0), 0);
    drop(exit);
    assert_eq!(waiter.join().unwrap(), 0);
    assert_eq!(conductor_codex_wait_for_exit(h, 0), 0);
}

fn open() -> u64 {
    let handle = conductor_codex_open();
    assert_ne!(handle, 0);
    handle
}

fn send(handle: u64, bytes: &[u8]) -> i32 {
    unsafe { conductor_codex_send(handle, bytes.as_ptr(), bytes.len()) }
}

fn read(handle: u64, buf: &mut [u8], timeout: u32) -> (i32, usize) {
    let mut len = usize::MAX;
    let status =
        unsafe { conductor_codex_recv(handle, buf.as_mut_ptr(), buf.len(), &mut len, timeout) };
    (status, len)
}

#[test]
fn validate_boundary_and_contain_panics() {
    assert_eq!(conductor_codex_abi_version(), 1);
    let h = open();
    unsafe {
        assert_eq!(conductor_codex_send(h, null(), 1), -2);
        assert_eq!(conductor_codex_recv(h, null_mut(), 0, null_mut(), 0), -2);
        assert_eq!(conductor_codex_recv(h, null_mut(), 1, &mut 0, 0), -2);
    }
    for bad in [b"".as_slice(), b"\n", b"1\n2", b"\xff"] {
        assert_eq!(send(h, bad), -2);
    }
    assert_eq!(send(h, b"panic"), -3);
    assert_eq!(conductor_codex_close(h), 0);
    let other = open();
    assert_ne!(h, other);
    assert_eq!(send(h, b"1"), -1);
    assert_eq!(conductor_codex_close(h), -1);
    assert_eq!(conductor_codex_close(other), 0);
}

#[test]
fn pressure_and_retry_preserve_order() {
    let h = open();
    let mut buf = [0; 3];
    assert_eq!(read(h, &mut buf, 0), (1, 0));
    for n in 0..4 {
        assert_eq!(send(h, format!("[{n}]\n").as_bytes()), 0);
    }
    assert_eq!(send(h, b"[4]"), 1);
    let mut length = 0;
    assert_eq!(
        unsafe { conductor_codex_recv(h, null_mut(), 0, &mut length, 0) },
        2
    );
    assert_eq!(length, 3);
    assert_eq!(send(h, b"[4]"), 0);
    assert_eq!(read(h, &mut buf[..2], 0), (2, 3));
    assert_eq!(buf, [0; 3]);
    for n in 0..5 {
        assert_eq!(read(h, &mut buf, 0), (0, 3));
        assert_eq!(&buf, format!("[{n}]").as_bytes());
    }
    assert_eq!(conductor_codex_close(h), 0);
}

#[test]
fn interrupt_during_read_and_close() {
    let h = open();
    let (tx, rx) = mpsc::channel();
    assert_eq!(send(h, b"turn/start"), 0);
    let reader = thread::spawn(move || {
        let mut buf = [0; 32];
        assert_eq!(read(h, &mut buf, 5000), (0, 14));
        assert_eq!(&buf[..14], b"turn/interrupt");
        tx.send(()).unwrap();
        assert_eq!(read(h, &mut buf, 5000), (-1, 0));
        tx.send(()).unwrap();
    });
    assert_eq!(send(h, b"turn/interrupt"), 0);
    rx.recv_timeout(Duration::from_secs(1)).unwrap();
    assert_eq!(send(h, b"wait-for-reader"), 0);
    assert_eq!(read(h, &mut [], 0), (-2, 0));
    assert_eq!(conductor_codex_close(h), 0);
    rx.recv_timeout(Duration::from_secs(1)).unwrap();
    reader.join().unwrap();
}

#[test]
fn concurrent_mock_roundtrips() {
    let start = Instant::now();
    thread::scope(|scope| {
        for id in 0..8 {
            scope.spawn(move || {
                let h = open();
                let frame = format!(r#"{{"id":{id},"method":"turn/steer"}}"#);
                let mut buf = [0; 128];
                for _ in 0..10000 {
                    assert_eq!(send(h, frame.as_bytes()), 0);
                    assert_eq!(read(h, &mut buf, 0), (0, frame.len()));
                    assert_eq!(&buf[..frame.len()], frame.as_bytes());
                }
                assert_eq!(conductor_codex_close(h), 0);
            });
        }
    });
    eprintln!(
        "80000 mock round trips, 8 concurrent handles: {:?}",
        start.elapsed()
    );
}

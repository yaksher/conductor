"""Sample idle CPU, RSS and macOS thread counts in a fresh process."""
import ctypes as c
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def sample(label):
    pid = str(os.getpid())
    threads = len(subprocess.check_output(["ps", "-M", "-p", pid]).splitlines()) - 1
    rss = int(subprocess.check_output(["ps", "-o", "rss=", "-p", pid]))
    print(label, threads, "threads", rss, "KiB RSS", flush=True)
    return threads


def run(path):
    sample("baseline")
    start = time.monotonic()
    lib = c.CDLL(path)
    lib.conductor_codex_open.restype = c.c_uint64
    handles = [lib.conductor_codex_open()]
    print("dlopen + first open", time.monotonic() - start, "seconds")
    time.sleep(.2)
    first = sample("one handle")
    handles.extend(lib.conductor_codex_open() for _ in range(31))
    assert all(handles)
    time.sleep(.2)
    assert sample("32 handles") <= first + 1
    buf = c.create_string_buffer(1024 * 1024)
    length = c.c_size_t()
    for i, handle in enumerate(handles[:8]):
        h = c.c_uint64(handle)
        start = time.monotonic()
        frame = json.dumps(dict(id=i, method="initialize", params={
            "clientInfo": {"name": "conductor", "version": "0.1.0"},
            "capabilities": {"experimentalApi": True, "requiredHumanApproval": True}
        })).encode()
        assert lib.conductor_codex_send(h, frame, len(frame)) == 0
        assert lib.conductor_codex_recv(h, buf, len(buf), c.byref(length), 10000) == 0
        reply = json.loads(buf[:length.value])
        assert reply["id"] == i and "userAgent" in reply["result"]
        frame = b'{"method":"initialized"}'
        assert lib.conductor_codex_send(h, frame, len(frame)) == 0
        print("initialize", i, time.monotonic() - start, "seconds")
        if i in (0, 7):
            sample(f"{i+1} initialized")
    time.sleep(1)
    cpu = time.process_time()
    time.sleep(3)
    print("idle CPU seconds over 3s", time.process_time() - cpu)
    sample("idle")
    for h in handles:
        assert lib.conductor_codex_close(c.c_uint64(h)) == 0
    for h in handles:
        assert lib.conductor_codex_wait_for_exit(c.c_uint64(h), 10000) == 0
    sample("closed")


if __name__ == "__main__":
    if len(sys.argv) == 3:
        run(sys.argv[1])
    else:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            (home / "config.toml").write_text('cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n')
            subprocess.run([sys.executable, str(Path(__file__).resolve()), str(Path(sys.argv[1]).resolve()), "child"],
                           cwd=home, env=dict(HOME=str(home), CODEX_HOME=str(home), PATH="/usr/bin:/bin",
                           HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1"), check=True, timeout=90)

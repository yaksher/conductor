"""Run against the built dylib with disposable homes and no inherited credentials."""
import base64
import ctypes as c
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time


def check_helper(library):
    helper = Path(library).resolve().with_name("conductor-codex-helper")
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp).resolve()
        env = dict(HOME=str(home), CODEX_HOME=str(home), PATH="/usr/bin:/bin")

        def invoke(*args, data="", expected=0):
            result = subprocess.run([helper, *args], text=True, input=data, capture_output=True,
                                    cwd=home, env=env, timeout=10)
            assert result.returncode == expected, (args[0], result.returncode, result.stderr)
            return result.stdout

        invoke("app-server", expected=64)
        assert not list(home.iterdir()), "unsupported mode ran CLI setup"
        invoke("--codex-run-as-apply-patch", "*** Begin Patch\n*** Add File: fixture\n+local\n*** End Patch\n")
        request = dict(operation="fs/readFile", params=dict(path=(home / "fixture").as_uri()))
        replies = invoke("--codex-run-as-fs-helper", data=(json.dumps(request) + "\n") * 2).splitlines()
        assert len(replies) == 2
        for line in replies:
            payload = json.loads(line)["payload"]
            assert base64.b64decode(payload["response"]["dataBase64"]) == b"local\n"
        assert invoke("--codex-run-as-arg0-exec-helper", "fixture", "/bin/sh", "-c", 'printf %s "$0"') == "fixture"
        print("helper dispatch passed")


def check(library, mode):
    bridge = c.CDLL(library)
    start = bridge.conductor_codex_open
    start.restype = c.c_uint64
    send = bridge.conductor_codex_send
    send.argtypes = [c.c_uint64, c.c_char_p, c.c_size_t]
    recv = bridge.conductor_codex_recv
    recv.argtypes = [c.c_uint64, c.c_void_p, c.c_size_t, c.POINTER(c.c_size_t), c.c_uint32]
    close = bridge.conductor_codex_close
    close.argtypes = [c.c_uint64]
    wait = bridge.conductor_codex_wait_for_exit
    wait.argtypes = [c.c_uint64, c.c_uint32]

    def write(handle, **frame):
        data = json.dumps(frame).encode()
        assert send(handle, data, len(data)) == 0

    events = []
    def read(handle, wanted):
        buffer, size = c.create_string_buffer(1024 * 1024), c.c_size_t()
        for _ in range(100):
            status = recv(handle, buffer, len(buffer), c.byref(size), 10000)
            assert status == 0, (mode, status, wanted)
            frame = json.loads(buffer[:size.value])
            if frame.get("method") == wanted or frame.get("id") == wanted:
                return frame
            assert "method" in frame and "id" not in frame
            events.append(frame)
        raise AssertionError("response starvation")

    handles = [start() for _ in range(2 if mode == "local" else 1)]
    for h in handles:
        assert h
        write(h, id="init", method="initialize", params={
            "clientInfo": {"name": "conductor", "version": "0.1.0"},
            "capabilities": {"experimentalApi": True, "requiredHumanApproval": True},
        })
    for h in handles:
        before = len(events)
        init = read(h, "init")
        if mode != "local":
            assert "local-only" in init["error"]["message"], init.keys()
            assert close(h) == 0
            assert wait(h, 10000) == 0
            return
        assert "userAgent" in init["result"]
        write(h, method="initialized")
        write(h, id=2, method="account/read", params={"refreshToken": False})
        assert read(h, 2)["result"]["account"] is None
        print("account updates before signed-out account/read reply:",
              sum(e["method"] == "account/updated" for e in events[before:]))
        assert wait(h, 0) != 0  # The initialized session is still active.
    assert close(handles[0]) == 0
    assert wait(handles[0], 10000) == 0
    h = handles[1]
    write(h, id=3, method="environment/add", params={})
    assert "local execution" in read(h, 3)["error"]["message"]
    # Real ordered notifications without a model. The fixture remains alive
    # until the steer rejection arrives and we explicitly release stdin.
    write(h, id=4, method="process/spawn", params={
        "command": ["/bin/sh", "-c", "printf first; read line; printf second"],
        "processHandle": "stream", "cwd": str(Path.cwd()),
        "streamStdin": True, "streamStdoutStderr": True, "timeoutMs": 10000,
    })
    spawned = read(h, 4)
    assert "result" in spawned, spawned
    first = next((e for e in events if e["method"] == "process/outputDelta"), None)
    first = first or read(h, "process/outputDelta")
    assert base64.b64decode(first["params"]["deltaBase64"]) == b"first"
    write(h, id="steer", method="turn/steer", params={
        "threadId": "nonexistent", "expectedTurnId": "none",
        "input": [{"type": "text", "text": "test"}],
    })
    error = read(h, "steer")["error"]
    assert error["code"] == -32600 and "invalid thread id" in error["message"]
    write(h, id=5, method="process/writeStdin", params={
        "processHandle": "stream", "closeStdin": True,
    })
    assert "result" in read(h, 5)
    if not any(e["method"] == "process/exited" for e in events):
        read(h, "process/exited")
    assert base64.b64decode([e["params"]["deltaBase64"] for e in events
                             if e["method"] == "process/outputDelta"][-1]) == b"second"

    # A normal close and a transport failure must both retire the actual
    # process before the next connection can reuse the same home and handle.
    for disconnect in (False, True):
        pidfile = Path(f"child-{disconnect}.pid")
        write(h, id=6, method="process/spawn", params={
            "command": ["/bin/sh", "-c", f"echo $$ > {pidfile}; exec /bin/sleep 30"],
            "processHandle": "active", "cwd": str(Path.cwd()), "timeoutMs": 30000,
        })
        assert "result" in read(h, 6)
        deadline = time.monotonic() + 3
        while not pidfile.exists() or not pidfile.stat().st_size:
            assert time.monotonic() < deadline, "child did not start"
            time.sleep(0.005)
        pid = int(pidfile.read_text())
        os.kill(pid, 0)
        if disconnect:
            # Invalid JSON after initialize makes serve exit before explicit close.
            assert send(h, b"{", 1) == 0
            buffer, size = c.create_string_buffer(1024 * 1024), c.c_size_t()
            while (status := recv(h, buffer, len(buffer), c.byref(size), 5000)) == 0:
                pass
            assert status == -1
        assert close(h) == 0
        assert wait(h, 10000) == 0
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError(f"child {pid} survived retirement")
        h = start()
        assert h
        write(h, id="init", method="initialize", params={
            "clientInfo": {"name": "conductor", "version": "0.1.0"},
            "capabilities": {"experimentalApi": True, "requiredHumanApproval": True},
        })
        assert "userAgent" in read(h, "init")["result"]
        write(h, method="initialized")
    assert close(h) == 0
    assert wait(h, 10000) == 0


if __name__ == "__main__":
    if len(sys.argv) == 3:
        check(*sys.argv[1:])
    else:
        check_helper(sys.argv[1])
        for case in ("local", "remote", "mixed"):
            with tempfile.TemporaryDirectory() as tmp, socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                listener.listen()
                endpoint = f"ws://127.0.0.1:{listener.getsockname()[1]}"
                home = Path(tmp).resolve()
                env = dict(HOME=str(home), CODEX_HOME=str(home), PATH="/usr/bin:/bin",
                           HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1")
                (home / "config.toml").write_text(
                    'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n')
                if case == "remote":
                    env["CODEX_EXEC_SERVER_URL"] = endpoint
                elif case == "mixed":
                    (home / "environments.toml").write_text(
                        'include_local = true\ndefault = "local"\n[[environments]]\n'
                        f'id = "remote"\nurl = "{endpoint}"\n')
                subprocess.run([sys.executable, str(Path(__file__).resolve()),
                                str(Path(sys.argv[1]).resolve()), case],
                               cwd=home, env=env, check=True, timeout=45)
                assert not select.select([listener], [], [], 0)[0], "unexpected remote connection"
                print(case, "passed")

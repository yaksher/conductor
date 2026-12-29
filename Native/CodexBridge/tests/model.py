"""Offline Responses API, sandbox and sustained load through the actual Swift transport."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        assert self.path.endswith("/responses")
        assert not self.headers.get("Authorization")
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        number = self.server.calls = self.server.calls + 1
        print("model request", number, flush=True)
        if number == 1:
            messages = [str(m["content"]) for m in body["input"]
                        if m.get("role") == "developer" and m.get("type") == "message"]
            assert "You are Codex, an agent based on GPT-6" in messages[0]
            assert "Use only project_dispatch" in messages[1]
            prompt = str(body["input"])
            assert "project_dispatch" in prompt and "exec_command" in prompt
            assert not any(key in prompt for key in ("spawn_agent", "send_input", "wait_agent"))
            print("stock base and managed developer instructions present, stock subagents references:",
                  messages[0].count("subagents"), flush=True)
        if number == 3:
            assert "operation not permitted" in str(body["input"]).lower()
            assert str(body["input"]).count("fixture result") >= 2
        if number == 4:
            assert "rejected by user" in str(body["input"])
        if "steered offline" in str(body["input"]):
            self.server.steered = True
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def emit(kind, **fields):
            event = json.dumps(dict(type="response." + kind, **fields))
            self.wfile.write(f"data: {event}\n\n".encode())
            self.wfile.flush()

        rid = f"response_{number}"
        emit("created", response=dict(id=rid))
        if number == 1:
            deadline = time.monotonic() + 10
            while not (self.server.home / "steered").exists():
                assert time.monotonic() < deadline
                time.sleep(.01)
            emit("completed", response=dict(id=rid, status="completed"))
            return
        if number == 5:
            (self.server.home / "streaming").touch()
            self.server.finished.wait(15)
            return
        if number <= 3:
            if number == 2:
                for i in range(2):
                    emit("output_item.done", item=dict(type="function_call", name="project_tasks",
                         call_id=f"task_{i}", arguments='{"action":"ready"}'))
                args = dict(cmd="echo ok > inside; echo outside > ../sibling/escape; "
                            f"/usr/bin/nc -z -w 1 127.0.0.1 {self.server.server_port} && echo net > network; "
                            "echo done > finished", login=False)
            else:
                args = dict(cmd="echo escaped > escalated", sandbox_permissions="require_escalated",
                            justification="Test denial in a disposable directory")
            item = dict(type="function_call", name="exec_command", call_id=f"call_{number}",
                        arguments=json.dumps(args))
        else:
            item = dict(type="message", role="assistant", id="msg_1",
                        content=[dict(type="output_text", text="done")])
        emit("output_item.done", item=item)
        emit("completed", response=dict(id=rid, status="completed"))


def run(bridge, swift):
    # Outside /tmp so a writable temporary directory cannot mask a sibling grant.
    with tempfile.TemporaryDirectory(dir=".build", prefix="codex-probe-") as tmp:
        home = Path(tmp).resolve()
        work = home / "work"
        work.mkdir()
        (home / "sibling").mkdir()
        env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), CODEX_HOME=str(home),
                   PATH="/usr/bin:/bin:/usr/sbin:/sbin", CONDUCTOR_CODEX_BACKEND="embedded",
                   HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1",
                   NO_PROXY="127.0.0.1", GIT_CONFIG_NOSYSTEM="1")
        subprocess.run(["git", "init", "-q", "-b", "main"], env=env, cwd=work, check=True)
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=local@example.invalid",
                        "commit", "-qm", "fixture", "--allow-empty"], env=env, cwd=work, check=True)
        contents = home / "Probe.app/Contents"
        mac = contents / "MacOS"
        mac.mkdir(parents=True)
        frameworks = contents / "Frameworks"
        frameworks.mkdir()
        for file in ("libconductor_codex.dylib", "conductor-codex-helper"):
            shutil.copy2(bridge / file, frameworks / file)
        exe = mac / "Probe"
        subprocess.run(["swiftc", "-parse-as-library", "-I", swift, swift / "ConductorCore.o",
                        Path(__file__).with_name("Probe.swift"), "-o", exe], check=True)
        with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
            server.calls = 0
            server.home = home
            server.finished = threading.Event()
            server.steered = False
            threading.Thread(target=server.serve_forever, daemon=True).start()
            (home / "config.toml").write_text(f"""
cli_auth_credentials_store = "file"
[analytics]
enabled = false
[sandbox_workspace_write]
writable_roots = [{json.dumps(str(home / 'sibling'))}]
[model_providers.offline]
name = "offline"
base_url = "http://127.0.0.1:{server.server_port}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
""")
            subprocess.run([exe], cwd=work, env=env, check=True, timeout=60)
            server.finished.set()
            server.shutdown()
            assert server.calls == 5 and server.steered
        assert (work / "inside").read_text() == "ok\n"
        assert (work / "finished").exists()
        for file in ("network", "escalated", "../sibling/escape"):
            assert not (work / file).exists(), file
        print("sandbox, network, approval and steer passed")


if __name__ == "__main__":
    run(Path(sys.argv[1]), Path(sys.argv[2]))

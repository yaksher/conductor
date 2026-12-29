"""Smoke-test a signed Code Mode host over the engine's gRPC stdio transport."""
import os
import select
import subprocess
import time
import sys
from pathlib import Path


def check(host):
    subprocess.run(["codesign", "--verify", "--strict", host], check=True)
    # HTTP/2 client preface, empty SETTINGS and a PING with an eight-byte nonce.
    preface = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    settings = bytes.fromhex("000000 04 00 00000000")
    ping = bytes.fromhex("000008 06 00 00000000") + b"codex-rs"
    ack = bytes.fromhex("000008 06 01 00000000") + b"codex-rs"
    with subprocess.Popen(
        [host, "--listen", "grpc+stdio://"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
    ) as process:
        try:
            process.stdin.write(preface + settings + ping)
            process.stdin.flush()
            deadline = time.monotonic() + 15
            response = b""
            while ack not in response:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([process.stdout], [], [], remaining)[0]:
                    raise TimeoutError(f"{host} did not acknowledge the HTTP/2 PING")
                data = os.read(process.stdout.fileno(), 4096)
                if not data:
                    raise RuntimeError(f"{host} closed stdout before acknowledging PING")
                response += data
            process.stdin.close()
            if process.wait(timeout=5) != 0:
                raise RuntimeError(f"{host} exited with {process.returncode}")
        finally:
            if process.poll() is None:
                process.kill()


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())

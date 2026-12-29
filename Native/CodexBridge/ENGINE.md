# Embedded Codex engine

Build on macOS with Xcode command line tools and a recent Rust stable toolchain
(tested with rustup stable 1.101.0 on Apple Silicon).

```sh
scripts/build-codex-bridge.sh
python3 Native/CodexBridge/tests/offline.py .build/codex-bridge/libconductor_codex.dylib
```

The script accepts an output directory as the first argument. It uses the
unoptimized development profile with debug info disabled and panic unwinding
enabled. The initial build downloads the pinned source and Cargo dependencies,
including V8 submodules. Allow several GB of disk space. The workspace cache
defaults to `~/Library/Caches/Conductor/codex-bridge` and can be relocated with
`CONDUCTOR_CODEX_CACHE`. Set `CARGO_NET_OFFLINE=true` for subsequent builds
with a populated cache. The manifest inherits upstream workspace dependencies
and is built inside the staged workspace via the script.

Keep `conductor-codex-helper` next to `libconductor_codex.dylib` and sign both
in the application bundle. The helper dispatches upstream argv0 modes such as
sandboxed filesystem access, exec and apply-patch. It has no app-server or
interactive CLI entry point. The library must stay loaded for process lifetime.
One shared four-worker Tokio runtime handles independent transport sessions.
Tokio blocking work and upstream services can create additional threads.

## Source and changes

[OpenAI Codex rust-v0.178.0](https://github.com/openai/codex/tree/rust-v0.178.0)
is distributed under the included LICENSE and NOTICE. The script verifies the
archive SHA-256, aligns upstream local package versions in Cargo.lock with the
release manifest, adds this crate and uses Cargo's locked dependency graph.
Upstream changes apply only to the staged copy.

* `bootstrap.rs` adds an entry point in the in-process server module so the
  client's actual initialize request and capabilities reach MessageProcessor.
  Upstream loads configuration, account policy, state and execution permissions.
* `local.rs` inspects the upstream prepared execution snapshot before any
  remote executor can start. Disabled, remote and mixed execution are rejected.
  The bridge also rejects adding or attaching environments after initialization.
* `transport.patch` uses upstream reserved delivery for all Conductor
  notifications. On processor loss or response serialization failure the
  bridge closes pending requests without inventing protocol errors.
  Genuine server errors retain their IDs, codes and data. Bounded ingress
  reports retryable queue pressure. An exhausted outbound queue disconnects.
* Credential and endpoint overrides normally stripped for a child process
  instead prevent embedded startup. Process-global environment values and
  working directory stay untouched. The library does not change model prompts.

The smoke test uses fresh homes, file-only auth storage, a signed-out account
and no turn starts. It checks two connections, ordered local process output,
a concurrent rejected steer, and execution-environment isolation. It does
not test authenticated generation or successful live steering.

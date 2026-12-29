# Embedded Codex engine

Build on macOS with Xcode command line tools and a recent Rust stable toolchain
(tested with rustup stable 1.101.0 on Apple Silicon).

```sh
scripts/build-codex-bridge.sh
python3 Native/CodexBridge/tests/offline.py .build/codex-bridge/libconductor_codex.dylib
```

The script accepts an output directory and then an optional `debug` (default)
or `release` profile. Both use unwinding and omit debug info. Release uses
optimization level 2, 16 codegen units, no LTO and stripped symbols. The initial build downloads the pinned source and Cargo dependencies,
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

## Staging and activation

From the repository root, with an already populated cache, run these serially.
Omit `CARGO_NET_OFFLINE=true` for the first dependency download.

```sh
RUSTC_WRAPPER='' CARGO_NET_OFFLINE=true scripts/build-app.sh release --embedded
RUSTC_WRAPPER='' CARGO_NET_OFFLINE=true scripts/build-metal.sh release --embedded
CONDUCTOR_CODEX_BACKEND=embedded scripts/test-daemons.sh release dist/embedded/Conductor.app
```

These commands stage and ad-hoc sign separate bundles under `dist/embedded`.
They do not install, register a login item or replace the ordinary builds.
Set `CODE_SIGN_IDENTITY` to sign all nested code and the bundle with one
identity. Both native files must be signed regular files in `Contents/Frameworks`.
Swift checks canonical paths, signature validity and helper executability before
loading. Ad-hoc signatures check integrity only and do not authenticate a publisher.
The loader also requires ABI 1 and the shutdown wait symbol.

Packaging and runtime selection are independent. Without the environment
opt-in a staged app still uses stdio. To activate, launch the desired
executable directly from a clean shell, for example

```sh
CONDUCTOR_CODEX_BACKEND=embedded dist/embedded/Conductor.app/Contents/MacOS/Conductor
CONDUCTOR_CODEX_BACKEND=embedded "dist/embedded/metal/Conductor Metal.app/Contents/MacOS/ConductorMetal"
```

Use a cold start. A running host or management service keeps its original
environment, and an existing registered menu may start services without the
variable. Changing the UI environment cannot switch those processes. Avoid
mixing installations or restarting services with active work. The isolated
daemon test checks the selected backend in both services via
`DaemonRuntime.status` (`embeddedCodex`) on launch, reconnect and restart.
It checks selection, not a live account. Metal uses the same core loader.
Explicit executables and custom arguments such as the restricted side chat
still use stdio. A missing or incompatible embedded library fails closed.

## Reproducing the offline checks

```sh
swift test --build-system swiftbuild
bin="$(swift build --build-system swiftbuild --configuration debug --show-bin-path)"
bridge=dist/embedded/Conductor.app/Contents/Frameworks
python3 Native/CodexBridge/tests/offline.py "$bridge/libconductor_codex.dylib"
python3 Native/CodexBridge/tests/idle.py "$bridge/libconductor_codex.dylib"
python3 Native/CodexBridge/tests/model.py "$bridge" "$bin"
```

The fixtures use disposable homes, file-only auth and no inherited credentials.
The ABI check starts independent sessions, checks ordered output and rejected
steering, then verifies a sleeping child is gone before immediate reuse after
both normal close and malformed input. A listening loopback socket detects
any attempted connection to a configured remote execution endpoint, including
a mixed configuration with local selected. The idle sample uses macOS `ps`.

The Swift probe uses a disposable Git checkout outside the temporary directory
grant. It builds real worker parameters, clears the shell mailbox environment
and substitutes a loopback Responses provider. This exercises the transport
below the normal ChatGPT account gate. The server checks that the request
has no Authorization header, retains the stock GPT-6.3 Astra developer base
and Conductor delegation guidance, and omits upstream spawning tools. The
stock base still mentions subagents in writing guidance. No prompts are saved.
Two project tool calls receive synthetic replies. A real sandbox command writes
inside the checkout, fails to write a configured sibling and cannot connect
to the loopback server. A second command requests escalation and is declined.
A concurrent local process supplies numbered output while the Swift consumer
deliberately sleeps. The probe verifies every byte, checks steering reached
the next model request and interrupts another active turn.

### Sample on Apple Silicon

The signed release dylib and helper measured 256,076,880 and 16,052,208 bytes
respectively. One run with the debug Swift probe and signed release Rust code
measured 205 ms through initialize, 0.53 ms for a steer acknowledgment, 0.07 ms
to write an approval reply, 0.83 ms through turn interruption and 1.61 ms to
stop. All 8,398,848 bytes matched. Peak RSS before comparison was 122 MiB,
including captured output. These are local samples, not latency guarantees.

The signed library added four runtime threads to a one-thread Python process
at both one and 32 open handles. Initializing sessions also starts upstream
services and blocking tasks. Total process threads reached 22 with one and
71 with eight initialized sessions, dropping to 27 immediately after close.
Eight idle sessions used about 93 MiB RSS including Python and 0.05 ms of
process CPU over a three-second sample. Startup, database backfill and thread
retirement timing vary. The four-worker runtime does not bound total threads.

### Limits

* Signed-out fixtures observed no initial account update. Swift synthetic
  tests cover early and late notifications. Authenticated identity changes,
  token refresh, production model output and enterprise policy were not tested.
* Swift event streams can accumulate backlog under prolonged load. Rust queue
  overflow disconnects instead of dropping frames. The measured finite load
  does not establish a global memory bound.
* Explicit native stop waits off actor for cleanup. If upstream cleanup stalls,
  that wait can delay replacement. Process exit, forced termination and
  authenticated long-running tools are outside the offline fixture.
* Workspace policy retains Codex temporary directory allowances. The sibling
  denial check deliberately uses a path outside those grants.
* The macOS release linker warned that the unwind section exceeds the compact
  table size. Panic unwinding remains enabled. The warning concerns exception
  performance. Distribution signing and notarization were not tested.

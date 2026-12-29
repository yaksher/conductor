# Embedded Codex engine

Build on macOS with Xcode command line tools and a recent Rust stable toolchain
(tested with rustup stable 1.101.0 on Apple Silicon).

```sh
scripts/build-codex-bridge.sh .build/codex-bridge/release release
python3 Native/CodexBridge/tests/offline.py .build/codex-bridge/release/libconductor_codex.dylib
```

The script accepts an output directory and then an optional `debug` (default)
or `release` profile. Both use unwinding and omit debug info. Release uses
speed optimization level 2, four codegen units, Cargo's ThinLTO profile and
stripped symbols. The standalone helper can use cross-crate ThinLTO. The
mixed rlib/cdylib target limits LTO coverage for the library. The rlib is
a build intermediate only. The mixed build produced a smaller shipped image
than a cdylib-only build with cross-crate inlining. Both retain the compiler’s
unwind tables, Darwin compact unwind and the C boundary’s panic handlers.

The initial build downloads the pinned source and Cargo dependencies,
including the Codex V8 archive and bindings verified against the pinned release manifests. Allow several GB of disk space. The workspace cache
defaults to `~/Library/Caches/Conductor/codex-bridge` and can be relocated with
`CONDUCTOR_CODEX_CACHE`. Set `CARGO_NET_OFFLINE=true` for subsequent builds
with a populated cache. The manifest inherits upstream workspace dependencies
and is built inside the staged workspace via the script.

Keep `conductor-codex-helper` next to `libconductor_codex.dylib` and sign both
in the application bundle. The helper dispatches upstream argv0 modes such as
sandboxed filesystem access, exec and apply-patch. It has no app-server or
interactive CLI entry point. It stays independently linked so a sandboxed
filesystem or exec child need not load the app-server image or its frameworks.
Both editions sign and install `codex-code-mode-host` in `Contents/MacOS`.
Upstream InstallContext looks beside the running executable for this host.
The library must stay loaded for process lifetime.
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
* `embedded.patch` separates the helper dispatch from standalone dotenv and
  PATH setup and omits the CLI startup configuration commands from the staged
  app-server library. Login, account and configuration RPCs still use the
  upstream processor.
* `transport.patch` uses upstream reserved delivery for all Conductor
  notifications. On processor loss or response serialization failure the
  bridge closes pending requests without inventing protocol errors.
  Genuine server errors retain their IDs, codes and data. Bounded ingress
  reports retryable queue pressure. An exhausted outbound queue disconnects.
* Credential and endpoint overrides normally stripped for a child process
  instead prevent embedded startup. Process-global environment values and
  working directory stay untouched. The library does not change model prompts.

## Packaging and upgrades

Both editions use the bundled Rust engine for login, project sessions, delegated
agents and private side chats. Debug and release builds share the optimized
Rust profile. The optional `--embedded` flag only changes the output folder to
`dist/embedded`. No runtime environment switch selects an external executable.

With the pinned cache populated, run these commands serially. Omit
`CARGO_NET_OFFLINE=true` on a first build.

```sh
RUSTC_WRAPPER='' CARGO_NET_OFFLINE=true scripts/build-app.sh release
RUSTC_WRAPPER='' CARGO_NET_OFFLINE=true scripts/build-metal.sh release
python3 Native/CodexBridge/tests/code_host.py dist/Conductor.app/Contents/MacOS/codex-code-mode-host
python3 Native/CodexBridge/tests/code_host.py dist/metal/Conductor.app/Contents/MacOS/codex-code-mode-host
scripts/test-daemons.sh release dist/Conductor.app --offline
scripts/test-daemons.sh release "dist/metal/Conductor.app" --offline
```

The scripts ad-hoc sign both files in `Contents/Frameworks`, the executables
and the app. Set `CODE_SIGN_IDENTITY` to use a signing identity. Swift checks
canonical paths, signature validity, helper executability, ABI 1 and the shutdown
wait symbol before use. Ad-hoc signatures check integrity only. A missing or
incompatible engine fails closed. A standalone SwiftPM executable has no
packaged engine. Only tests explicitly injecting an executable use stdio.

Before upgrading, finish active work and quit the previous app and background
menu. The daemon wire version rejects older processes before they can handle
requests. Conductor never forces an older service to exit. The disposable
daemon probe initializes the signed client with a file-only signed-out home,
checks both services loaded their libraries, then exercises reconnect and
cold restart with a stale `CONDUCTOR_CODEX_BACKEND=stdio` setting.

Side chats pass typed settings in a private initialization envelope. The bridge
removes it before dispatch and applies the settings to the session's startup
and thread configuration. Swift checks the effective settings, sandbox, tool
inventory and environment before sending a question.

## Reproducing the offline checks

```sh
swift test --build-system swiftbuild
bin="$(swift build --build-system swiftbuild --configuration debug --show-bin-path)"
bridge=dist/Conductor.app/Contents/Frameworks
python3 Native/CodexBridge/tests/offline.py "$bridge/libconductor_codex.dylib"
python3 Native/CodexBridge/tests/idle.py "$bridge/libconductor_codex.dylib"
python3 Native/CodexBridge/tests/model.py "$bridge" "$bin"
rustc +stable --edition=2024 -C opt-level=2 -C codegen-units=4 -C lto=thin -C panic=unwind \
    --test Native/CodexBridge/tests/ffi.rs -o .build/check-codex-ffi
.build/check-codex-ffi --nocapture
for file in "$bridge"/{libconductor_codex.dylib,conductor-codex-helper}; do
    stat -f '%N %z' "$file"
    size -m "$file"
done
```

The fixtures use disposable homes, file-only auth and no inherited credentials.
The helper check exercises apply-patch, repeated filesystem reads and argv0
execution in a disposable directory. Unsupported modes must exit with status
64 without creating CLI aliases. The ABI check starts independent sessions,
checks ordered output and rejected steering, then verifies a sleeping child is gone before immediate reuse after
both normal close and malformed input. A listening loopback socket detects
any attempted connection to a configured remote execution endpoint, including
a mixed configuration with local selected. The idle sample uses macOS `ps`.

The Swift probe uses a disposable Git checkout outside the temporary directory
grant. It builds real worker parameters, clears the shell mailbox environment
and substitutes a loopback Responses provider. It verifies that private side-chat overrides stay scoped to their handle. This exercises the transport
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

### Release measurements on Apple Silicon

With Rust 1.101.0 and ad hoc signatures, both products together shrank by
49,306,496 bytes (18.1%). The previous release used 16 codegen units and
disabled LTO. The table gives bytes from `stat` and Mach-O section sizes
from `size -m`.

| Product | Previous | Current | Previous __eh_frame | Current __eh_frame |
|---|---:|---:|---:|---:|
| Library | 255,796,848 | 207,832,464 | 32,080,508 | 19,820,340 |
| Helper | 16,052,208 | 14,710,096 | 1,684,944 | 1,119,852 |

The experiment with a single cdylib output
and LLVM’s optional noncanonical compact unwind encoding measured 216,988,144
bytes for the library. The mixed target measured 207,733,920 bytes before
the CLI cleanup. Three alternating pairs of loopback model runs measured
median initialization times of 180 and 187 ms respectively. Median steering
acknowledgments were 0.60 and 0.57 ms and median interrupts were 1.27 and
1.02 ms. These small samples do not establish a speed difference. Both
variants passed all three runs. The release uses the smaller mixed target
and does not require a toolchain-specific LLVM switch.

The locked dependency graph contains multiple incompatible release lines
for some crates. The normal dependency tree had no distinct versions in
the same Cargo-compatible range to consolidate. The bridge requests only
the Tokio features it uses. Other upstream crates still request additional
features, including the full runtime. No account, transport, TLS or sandbox
dependencies are overridden.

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

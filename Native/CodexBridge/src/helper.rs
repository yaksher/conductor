// Only upstream sandbox re-entry (filesystem, arg0 exec and apply-patch).
// There is deliberately no CLI or app-server entry point.
fn main() {
    codex_arg0::conductor_dispatch_helper();
    std::process::exit(64);
}

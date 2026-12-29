// Only upstream sandbox re-entry (filesystem, arg0 exec and apply-patch).
// There is deliberately no CLI or app-server entry point.
fn main() {
    let _guard = codex_arg0::arg0_dispatch();
    std::process::exit(64);
}

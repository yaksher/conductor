// Included in codex_exec_server::environment_bootstrap by build-codex-bridge.sh.
// Inspect discovery before build() can open a remote execution transport.
impl PreparedEnvironmentManager {
    pub fn conductor_local_only(&self) -> bool {
        match &self.source {
            PreparedEnvironmentSource::Noise(_) => false,
            PreparedEnvironmentSource::Snapshot(snapshot) => {
                snapshot.include_local
                    && snapshot.environments.is_empty()
                    && matches!(&snapshot.default, EnvironmentDefault::EnvironmentId(id)
                        if id == crate::environment::LOCAL_ENVIRONMENT_ID)
            }
        }
    }
}

// Included inside codex_app_server::in_process by build-codex-bridge.sh. Keep initialize
// on the wire so the caller gets the server's actual response and request ID.
pub async fn conductor_start(
    initialize: InitializeParams,
    helper: std::path::PathBuf,
    overrides: Vec<(String, TomlValue)>,
) -> IoResult<InProcessClientHandle> {
    let arg0_paths = Arg0DispatchPaths {
        codex_self_exe: Some(helper.clone()),
        ..Default::default()
    };
    let home = codex_core::config::find_codex_home()?;
    let prepared = EnvironmentManager::prepare_from_codex_home(&home)
        .await
        .map_err(IoError::other)?;
    if !prepared.conductor_local_only() {
        return Err(IoError::new(
            ErrorKind::Unsupported,
            "Conductor requires a local-only Codex execution environment",
        ));
    }
    let cwd = std::env::home_dir().ok_or_else(|| IoError::other("missing home directory"))?;
    let loader_overrides = LoaderOverrides::default();
    let policy = EmbeddedNetworkPolicy::load(&loader_overrides).await;
    let thread_config_loader = Arc::new(codex_config::NoopThreadConfigLoader);
    let manager = ConfigManager::new(
        home.to_path_buf(),
        overrides.clone(),
        loader_overrides.clone(),
        false,
        Default::default(),
        arg0_paths.clone(),
        thread_config_loader.clone(),
    )
    .with_embedded_network_policy(policy.clone());
    let mut config = manager.load_startup_config(Some(cwd)).await?.config;
    config.auth_config().validate()?;
    policy.activate(&mut config);
    let paths = codex_exec_server::ExecServerRuntimeOptions::new(helper, None)?;
    #[cfg(target_os = "macos")]
    let paths = paths.with_allowed_symlinked_codex_home(
        codex_config::allowed_symlinked_codex_home(&config.config_layer_stack, &config.codex_home),
    );
    let environments = prepared
        .build(Some(paths), policy.bind(config.http_client_factory()))
        .map_err(IoError::other)?;
    let state_db = codex_core::init_state_db(&config).await;
    let mut config_warnings = Vec::new();
    if let Ok(Some(err)) = check_execpolicy_for_warnings(&config.config_layer_stack).await {
        let (path, range) = crate::exec_policy_warning_location(&err);
        config_warnings.push(ConfigWarningNotification {
            summary: "Error parsing rules; custom rules not applied.".to_string(),
            details: Some(err.to_string()),
            path,
            range,
        });
    }
    Box::pin(start_uninitialized(InProcessStartArgs {
        arg0_paths,
        config: Arc::new(config),
        cli_overrides: overrides,
        loader_overrides,
        strict_config: false,
        cloud_config_bundle: Default::default(),
        embedded_network_policy: policy,
        thread_config_loader,
        feedback: CodexFeedback::new(),
        log_db: None,
        state_db,
        environment_manager: Arc::new(environments),
        config_warnings,
        session_source: SessionSource::VSCode,
        enable_codex_api_key_env: false,
        initialize,
        channel_capacity: DEFAULT_IN_PROCESS_CHANNEL_CAPACITY,
    }))
    .await
}

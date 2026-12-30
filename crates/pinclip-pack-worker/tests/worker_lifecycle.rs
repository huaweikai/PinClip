use pinclip_core::pack_worker;

#[test]
fn worker_reuses_process_and_restarts_cleanly_on_pack_upgrade_shutdown() {
    let bin = env!("CARGO_BIN_EXE_PinClip-PackWorker");
    assert!(
        bin.to_ascii_lowercase().contains("pinclip"),
        "expected binary path to contain pinclip: {bin}"
    );
    std::env::set_var("PINCLIP_PACK_WORKER_BIN", bin);

    let pid1 = pack_worker::ping_worker().expect("spawn worker #1");
    assert_ne!(pid1, std::process::id(), "worker must run in a child process");

    // Repeated calls reuse the warm worker process.
    let pid1_again = pack_worker::ping_worker().expect("reuse worker #1");
    assert_eq!(pid1, pid1_again);

    // Simulating pack install/upgrade shuts down the old worker process.
    pack_worker::shutdown_worker();

    // Next call spawns a fresh worker process (ready to load upgraded runtime & models).
    let pid2 = pack_worker::ping_worker().expect("spawn worker #2");
    assert_ne!(pid2, std::process::id());
    assert_ne!(pid1, pid2, "worker must be a fresh process after shutdown");

    pack_worker::shutdown_worker();
}

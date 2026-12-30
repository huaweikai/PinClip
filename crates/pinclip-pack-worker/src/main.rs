fn main() {
    if let Err(err) = pinclip_core::pack_worker::run_worker_stdio_loop() {
        eprintln!("[PinClip-PackWorker] fatal: {err}");
        std::process::exit(1);
    }
}

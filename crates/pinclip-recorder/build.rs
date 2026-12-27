fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=native/mac_recorder.m");
        cc::Build::new()
            .file("native/mac_recorder.m")
            .flag("-fobjc-arc")
            .flag("-mmacosx-version-min=13.0")
            .compile("pinclip_mac_recorder");

        for fw in [
            "Foundation",
            "CoreGraphics",
            "CoreMedia",
            "CoreVideo",
            "AVFoundation",
            "ScreenCaptureKit",
        ] {
            println!("cargo:rustc-link-lib=framework={fw}");
        }
    }
}

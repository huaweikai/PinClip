fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=native/vision_ocr.m");
        let min_os = std::env::var("MACOSX_DEPLOYMENT_TARGET")
            .unwrap_or_else(|_| "13.0".to_string());
        cc::Build::new()
            .file("native/vision_ocr.m")
            .flag("-fobjc-arc")
            .flag(format!("-mmacosx-version-min={min_os}"))
            .compile("pinclip_core_vision_ocr");
        println!("cargo:rustc-link-lib=framework=Foundation");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=Vision");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
    }
}

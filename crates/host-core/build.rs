fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    println!("cargo:rerun-if-changed=src/vt_h264.m");
    println!("cargo:rerun-if-changed=src/mac_capture.m");
    println!("cargo:rerun-if-changed=src/mac_taskbar.m");
    cc::Build::new()
        .file("src/vt_h264.m")
        .file("src/mac_capture.m")
        .file("src/mac_taskbar.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .compile("rd_vt_h264");
    for framework in [
        "ScreenCaptureKit",
        "VideoToolbox",
        "CoreVideo",
        "CoreMedia",
        "Accelerate",
        "Foundation",
        "ApplicationServices",
        "AppKit",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

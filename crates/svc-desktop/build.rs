fn main() {
    println!("cargo:rerun-if-changed=macos/sck_capture.swift");

    #[cfg(target_os = "macos")]
    {
        let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
        if target_os == "macos" {
            let out_dir = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap());
            // OUT_DIR is typically `<workspace>/target/<profile>/build/<crate>/out` -> 3 parents up is `target/<profile>`
            if let Some(profile_dir) = out_dir
                .parent()
                .and_then(|p| p.parent())
                .and_then(|p| p.parent())
            {
                let dest = profile_dir.join("qlink-sck-capture");
                let status = std::process::Command::new("swiftc")
                    .args([
                        "-O",
                        "-swift-version",
                        "5",
                        "macos/sck_capture.swift",
                        "-o",
                    ])
                    .arg(&dest)
                    .args([
                        "-framework",
                        "ScreenCaptureKit",
                        "-framework",
                        "CoreImage",
                        "-framework",
                        "CoreGraphics",
                        "-framework",
                        "CoreMedia",
                        "-framework",
                        "CoreVideo",
                        "-framework",
                        "Metal",
                        "-framework",
                        "VideoToolbox",
                        "-framework",
                        "AppKit",
                    ])
                    .status();
                match status {
                    Ok(s) if s.success() => {}
                    _ => {
                        println!(
                            "cargo:warning=failed to build qlink-sck-capture helper; falling back to screencapture CLI"
                        );
                    }
                }
            }
        }
    }
}

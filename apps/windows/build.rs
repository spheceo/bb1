fn main() {
    // The build number (commit count, as on the Mac), for updates. BB1_BUILD overrides it.
    println!("cargo:rerun-if-env-changed=BB1_BUILD");
    println!("cargo:rerun-if-changed=../../.git/HEAD");
    println!("cargo:rerun-if-changed=../../.git/refs/heads");
    let build = std::env::var("BB1_BUILD").ok().or_else(|| {
        let out = std::process::Command::new("git").args(["rev-list", "--count", "HEAD"]).output().ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
    });
    if let Some(b) = build.filter(|b| !b.is_empty() && b.chars().all(|c| c.is_ascii_digit())) {
        println!("cargo:rustc-env=BB1_BUILD={b}");
    }
    // Built from a release's tag (v0.0.1)? Then it calls itself that, otherwise nightly-N.
    println!("cargo:rerun-if-changed=../../.git/refs/tags");
    println!("cargo:rerun-if-changed=../../.git/packed-refs");
    let tag = std::process::Command::new("git").args(["describe", "--tags", "--exact-match", "--match", "v*"]).output().ok()
        .filter(|o| o.status.success()).map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string());
    if let Some(version) = tag.as_deref().and_then(|t| t.strip_prefix('v')) {
        println!("cargo:rustc-env=BB1_RELEASE_VERSION={version}");
    }
    // A release build on GitHub that doesn't know its version mustn't go out.
    println!("cargo:rerun-if-env-changed=GITHUB_REF");
    if let Some(want) = std::env::var("GITHUB_REF").ok().as_deref().and_then(|r| r.strip_prefix("refs/tags/v")) {
        assert_eq!(tag.as_deref().and_then(|t| t.strip_prefix('v')), Some(want), "the release's tag wasn't found in git");
    }
    // The shared React UI (apps/ui), built to one self-contained page: embedded when it's there.
    println!("cargo::rustc-check-cfg=cfg(bb1_ui)");
    println!("cargo:rerun-if-changed=../ui/dist/index.html");
    if std::path::Path::new("../ui/dist/index.html").exists() {
        println!("cargo:rustc-cfg=bb1_ui");
    } else if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        println!("cargo:warning=apps/ui isn't built: the window will say how (cd apps/ui && bun install && bun run build)");
    }
    // Icon, manifest (modern controls, per-monitor DPI) and version info for bb1.exe.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        println!("cargo:rerun-if-changed=res");
        embed_resource::compile("res/bb1.rc", embed_resource::NONE).manifest_required().unwrap();
    }
}

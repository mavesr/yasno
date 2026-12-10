fn main() {
    // Icon, version information and manifest for the Windows executable.
    if std::env::var("CARGO_CFG_WINDOWS").is_ok() {
        embed_resource::compile("res/yasno.rc", embed_resource::NONE).manifest_optional().unwrap();
    }
    // The key diagnostic journals are sent with (docs/diagnostics.md): a token that can write only
    // to the journal repository, from the CI secret, never from the source. Kept as bytes mixed
    // with a constant (not a secret then, only not found by a plain search of the executable).
    println!("cargo:rerun-if-env-changed=YASNO_DIAGNOSTICS_TOKEN");
    let token = std::env::var("YASNO_DIAGNOSTICS_TOKEN").unwrap_or_default();
    let token = token.trim();
    let bytes: Vec<String> = token.bytes().enumerate().map(|(i, b)| (b ^ 0x5a ^ (i as u8).wrapping_mul(31)).to_string()).collect();
    let out = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("diagnostic_key.rs");
    std::fs::write(out, format!("pub const DIAGNOSTIC_KEY: &[u8] = &[{}];\n", bytes.join(", "))).unwrap();
}

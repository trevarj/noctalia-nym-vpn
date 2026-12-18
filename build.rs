fn main() -> std::io::Result<()> {
    println!("cargo::rerun-if-changed=proto/nym_vpn_service.proto");
    tonic_prost_build::configure()
        .build_server(false)
        .compile_protos(&["proto/nym_vpn_service.proto"], &["proto"])
}

{
  lib,
  rustPlatform,
  protobuf,
  systemd,
}:

rustPlatform.buildRustPackage {
  pname = "noctalia-nymvpn";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./build.rs
      ./proto
      ./src
      ./tests/helper.rs
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;
  nativeBuildInputs = [ protobuf ];
  env.SYSTEMCTL = lib.getExe' systemd "systemctl";
  doCheck = true;

  meta = {
    description = "Local NymVPN status and action helper for Noctalia";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
    mainProgram = "noctalia-nymvpn";
  };
}

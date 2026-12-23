{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
    noctalia.url = "github:noctalia-dev/noctalia/102ad37c506cfa11607b041bb1f32e9c1cac1b36";
  };

  outputs =
    { nixpkgs, noctalia, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      eachSystem = nixpkgs.lib.genAttrs systems;
      helper = pkgs: pkgs.callPackage ./package.nix { };
    in
    {
      packages = eachSystem (
        system:
        let
          package = helper nixpkgs.legacyPackages.${system};
        in
        {
          default = package;
          noctalia-nymvpn = package;
        }
      );
      devShells = eachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        rec {
          default = pkgs.mkShell {
            packages = [
              pkgs.cargo
              pkgs.luau
              pkgs.nixfmt
              pkgs.protobuf
              pkgs.python3
              pkgs.rustc
              pkgs.rustfmt
              noctalia.packages.${system}.default
            ];
            env.SYSTEMCTL = "${pkgs.systemd}/bin/systemctl";
          };
          preview = pkgs.mkShell {
            inputsFrom = [ default ];
            packages = [
              pkgs.bubblewrap
              pkgs.dbus
              pkgs.grim
              pkgs.libnotify
              pkgs.sway
              pkgs.wtype
            ];
          };
        }
      );
      formatter = eachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt-tree);
    };
}

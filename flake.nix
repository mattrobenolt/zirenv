{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      flake-parts,
      nixpkgs,
      baskingspot,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      perSystem =
        { system, ... }:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ baskingspot.overlays.default ];
          };
        in
        {
          packages = rec {
            zirenv = pkgs.callPackage ./nix/package.nix { };
            default = zirenv;
          };

          devShells.default = pkgs.mkShell {
            packages = with pkgs; [
              (zig-bin.fromBuildZon ./build.zig.zon).complete
              actionlint
              bats
              direnv
              hyperfine
              just
              pinact
              zsh
            ];
          };
        };
    };
}

{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-env = {
      url = "github:mattrobenolt/flake-env";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      baskingspot,
      flake-env,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = with inputs.baskingspot.flakeModules; [ shed ];

      flake =
        let
          homeModule = import ./nix/home-manager.nix { inherit self flake-env; };
        in
        {
          homeManagerModules = {
            default = homeModule;
            zirenv = homeModule;
          };
          homeModules = {
            default = homeModule;
            zirenv = homeModule;
          };
        };

      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      perSystem =
        { system, config, ... }:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ baskingspot.overlays.default ];
          };
        in
        {
          formatter = pkgs.nixfmt-tree;

          packages = rec {
            zirenv = pkgs.callPackage ./nix/package.nix { };
            default = zirenv;
          };

          devShells.default = pkgs.mkShell {
            inputsFrom = [ config.devShells.shed ];

            packages =
              with pkgs;
              [
                (zig-bin.fromBuildZon ./build.zig.zon).complete
                actionlint
                bats
                direnv
                elvish
                fish
                hyperfine
                just
                murex
                pinact
                powershell
                tcsh
                vim
                zsh
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.perf ];
          };
        };
    };
}

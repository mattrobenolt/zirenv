# Home Manager: zirenv as the direnv implementation.
#
# `programs.direnv` does the real work — the shell hooks, direnv.toml, the
# nix-direnv option — so this module only swaps the package and turns the
# module on. The package it installs has both names in `bin/`: home-manager
# hooks the shell with `bin/direnv`, and scripts written against direnv
# (`direnv exec`, editor plugins) keep working, while `zirenv` is there for
# the messages that tell you to run it.
{
  self,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.zirenv;
  zirenv = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
  package = pkgs.runCommand "zirenv-direnv" { meta.mainProgram = "direnv"; } ''
    mkdir -p $out/bin
    ln -s ${zirenv}/bin/zirenv $out/bin/direnv
    ln -s ${zirenv}/bin/zirenv $out/bin/zirenv
  '';
in
{
  options.programs.zirenv = {
    enable = lib.mkEnableOption "zirenv as the direnv implementation";

    package = lib.mkOption {
      type = lib.types.package;
      default = package;
      description = ''
        The package that provides both `direnv` and `zirenv` in `bin/`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    programs.direnv.enable = true;
    programs.direnv.package = lib.mkDefault cfg.package;
  };
}

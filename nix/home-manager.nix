# Home Manager: zirenv as the direnv implementation.
#
# `programs.direnv` does the real work — the shell hooks, direnv.toml, the
# nix-direnv option — so this module only swaps the package and turns the
# module on. By default the binary is installed as `direnv`: home-manager
# hooks the shell with `bin/direnv`, and scripts written against direnv
# (`direnv exec`, editor plugins) keep working. The project's own name is
# optional, because a replacement that presents itself as direnv has no use
# for a second spelling.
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
  package =
    pkgs.runCommand "zirenv-direnv"
      {
        # Home-manager asks the package for its main program when it builds the
        # hooks; `direnv` wins whenever it is installed.
        meta.mainProgram = if builtins.elem "direnv" cfg.binaries then "direnv" else "zirenv";
      }
      ''
        mkdir -p $out/bin
        ${lib.concatMapStringsSep "\n" (
          name: "ln -s ${lib.getExe cfg.package} $out/bin/${name}"
        ) cfg.binaries}
      '';
in
{
  options.programs.zirenv = {
    enable = lib.mkEnableOption "zirenv as the direnv implementation";

    package = lib.mkOption {
      type = lib.types.package;
      default = zirenv;
      description = ''
        The zirenv package to install. It is wrapped with the names chosen in
        {option}`binaries`.
      '';
    };

    binaries = lib.mkOption {
      type = lib.types.nonEmptyListOf (
        lib.types.enum [
          "direnv"
          "zirenv"
        ]
      );
      default = [ "direnv" ];
      description = ''
        Names to install in `bin/`. Home-manager's direnv hooks call
        `direnv`; add `zirenv` to keep the project's name on `PATH` as well.

        The first available of `direnv` and `zirenv` becomes the package's
        main program, so the hooks keep working either way.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    programs.direnv.enable = true;
    programs.direnv.package = lib.mkDefault package;
  };
}

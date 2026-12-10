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
  flake-env,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.zirenv;
  system = pkgs.stdenv.hostPlatform.system;
  zirenv = self.packages.${system}.default;
  flakeEnv = flake-env.packages.${system}.default;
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

    flake-env = {
      enable = lib.mkEnableOption "flake-env integration";

      package = lib.mkOption {
        type = lib.types.package;
        default = flakeEnv;
        description = ''
          The flake-env package whose {file}`share/flake-env/direnvrc` is
          installed into {file}`direnv/lib/`. Override this to follow your own
          flake-env input instead of the revision zirenv pins.
        '';
      };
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

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      programs.direnv.enable = true;
      programs.direnv.package = lib.mkDefault package;
    })
    (lib.mkIf (cfg.enable && cfg.flake-env.enable) {
      programs.direnv.nix-direnv.enable = lib.mkDefault false;
      xdg.configFile."direnv/lib/flake-env.sh".source =
        "${cfg.flake-env.package}/share/flake-env/direnvrc";
    })
    {
      assertions = [
        {
          assertion = !(cfg.enable && cfg.flake-env.enable && config.programs.direnv.nix-direnv.enable);
          message = "programs.zirenv.flake-env replaces nix-direnv: both provide use_flake. Turn one off.";
        }
      ];
    }
  ];
}

# zirenv for `nix run github:mattrobenolt/zirenv`.
#
# The Zig dependencies come from build.zig.zon.nix (`just zon2nix` regenerates
# it after a dependency bump), so the build needs no network. The version is
# read from build.zig.zon for the same reason ziglint does: a Nix build has no
# `.git`, so `git describe` cannot answer.
{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
}:
let
  version = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
  zigPackages = callPackage ../build.zig.zon.nix { };
in
stdenv.mkDerivation {
  pname = "zirenv";
  inherit version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../src
    ];
  };
  nativeBuildInputs = [ zig_0_17.hook ];
  zigBuildFlags = [
    "-Doptimize=fast"
    "-Dversion=${version}"
    "--system"
    "${zigPackages}"
  ];
  meta = {
    description = "A direnv that costs nothing when nothing changed";
    homepage = "https://github.com/mattrobenolt/zirenv";
    license = lib.licenses.mit;
    mainProgram = "zirenv";
    platforms = lib.platforms.unix;
  };
}

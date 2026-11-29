{ lib }:
let
  # The whole mechanism is imported for every tree. Which resources end up in
  # the tree is decided by the modules the caller passes in.
  baseModules = [
    ../modules/options.nix
    ../modules/activation.nix
    ../modules/files.nix
    ../modules/registry.nix
    ../modules/fonts.nix
    ../modules/wslconfig.nix
    ../modules/winget.nix
    ../modules/programs/herdr-app.nix
  ];

  eval =
    {
      name,
      pkgs,
      treeType,
      modules,
      flakeRev,
    }:
    lib.evalModules {
      class = "windows";
      specialArgs = {
        inherit
          name
          pkgs
          treeType
          flakeRev
          ;
      };
      modules = baseModules ++ modules;
    };
in
{
  # User scope (HKCU, %USERPROFILE%). `name` is the identity of the tree and
  # follows the "<windows user>@<host>" convention; the Windows user name is
  # taken from it.
  mkWindowsHome =
    {
      name,
      pkgs,
      modules ? [ ],
      flakeRev ? "unknown",
    }:
    eval {
      inherit
        name
        pkgs
        modules
        flakeRev
        ;
      treeType = "home";
    };

  # System scope (HKLM, machine wide). `name` is a plain tree name without a
  # user part. The tree evaluates today but has no resources of its own yet:
  # writing HKLM requires staging and one elevation prompt, which is not
  # implemented.
  mkWindows =
    {
      name,
      pkgs,
      modules ? [ ],
      flakeRev ? "unknown",
    }:
    eval {
      inherit
        name
        pkgs
        modules
        flakeRev
        ;
      treeType = "system";
    };
}

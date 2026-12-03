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
    ../modules/home-manager.nix
    ../modules/programs/herdr-app.nix
  ];

  homeManagerLib = import ./home-manager.nix { inherit lib; };

  eval =
    {
      name,
      pkgs,
      treeType,
      modules,
      flakeRev,
      homeManager,
    }:
    lib.evalModules {
      class = "windows";
      specialArgs = {
        inherit
          name
          pkgs
          treeType
          flakeRev
          homeManager
          ;
      };
      modules = baseModules ++ modules;
    };
in
{
  # The Home Manager mapping is exported on its own as well: a module can turn
  # one evaluated Home Manager configuration into `home.file` entries without
  # going through the tree options of `home-manager`.
  inherit (homeManagerLib) homeManagerFiles mkHomeManagerConfiguration;

  # User scope (HKCU, %USERPROFILE%). `name` is the identity of the tree and
  # follows the "<windows user>@<host>" convention; the Windows user name is
  # taken from it.
  mkWindowsHome =
    {
      name,
      pkgs,
      modules ? [ ],
      flakeRev ? "unknown",
      # The Home Manager instance to evaluate `home-manager.modules` with. It is
      # passed in for the same reason `pkgs` is: importing it here would drag a
      # second nixpkgs into the evaluation and give every generated file a
      # different store path. Trees that do not use Home Manager leave it out.
      homeManager ? null,
    }:
    eval {
      inherit
        name
        pkgs
        modules
        flakeRev
        homeManager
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
      # A system tree has no Windows user profile to write into; using Home
      # Manager there is rejected by modules/home-manager.nix.
      homeManager = null;
    };
}

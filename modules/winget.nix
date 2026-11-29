{
  config,
  lib,
  treeType,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config;

  packages = cfg.winget.packages;

  # The attribute name is the package id, which is also the resource key: an id
  # that appears twice is a mistake the Nix side cannot even express.
  items = lib.mapAttrsToList (id: package: {
    kind = "winget";
    key = "winget:${id}";
    packageId = id;
    packageSource = package.source;
    packageScope = package.scope;
  }) packages;

  machineScope = lib.filter (id: packages.${id}.scope == "machine") (lib.attrNames packages);
in
{
  options.winget = {
    executable = mkOption {
      type = types.nullOr types.str;
      default =
        if treeType == "home" then "${cfg.localAppData}/Microsoft/WindowsApps/winget.exe" else null;
      description = ''
        `winget.exe` as a WSL path. The default is the app execution alias in
        `%LOCALAPPDATA%\Microsoft\WindowsApps`: `winget` is a Store app, not a
        file under `System32`, and the alias resolves when it is called by its
        full path.
      '';
    };

    timeout = mkOption {
      type = types.ints.positive;
      default = 900;
      description = ''
        Seconds one `winget install` or `winget uninstall` may take before it is
        killed. An installer that waits for input can otherwise hang the whole
        apply.
      '';
    };

    packages = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            source = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "msstore";
              description = ''
                Winget source to install from. `null` leaves the choice to
                winget, which is the machine's configured default source.
              '';
            };

            scope = mkOption {
              type = types.enum [
                "user"
                "machine"
              ];
              default = "user";
              description = ''
                Install scope. Only `user` is implemented: a machine wide
                install needs one elevation prompt, which a home tree never
                has, and a system tree cannot apply yet.
              '';
            };
          };
        }
      );
      default = { };
      example = lib.literalExpression ''
        {
          "7zip.7zip" = { };
          "Mozilla.Firefox" = { };
          "Some.Store.App" = { source = "msstore"; };
        }
      '';
      description = ''
        Packages to install for the Windows user. The attribute name is the
        winget package id and is matched exactly, so it must be spelled as the
        manifest spells it.

        Whatever version winget installs is left alone afterwards: a package
        that updates itself is still "installed", and `--no-upgrade` means
        applying twice does not reinstall it. Removing a package from this
        attribute set uninstalls it, but only when the journal proves this tree
        installed it.

        Installing machine wide is out of reach here; a package that only ships
        a machine wide installer fails at apply time with winget's own message.
      '';
    };
  };

  config = {
    _resourceBatches =
      if treeType != "home" && packages != { } then
        throw "nix-windows: winget only exists in windowsHomeConfigurations; packages are installed into a Windows user's profile"
      else if packages != { } && builtins.isNull cfg.winget.executable then
        throw "nix-windows: winget.executable is null, so a winget package cannot be installed"
      else if machineScope != [ ] then
        throw ''
          nix-windows: winget package(s) ${lib.concatStringsSep ", " machineScope} ask for scope = "machine".
          A machine wide install needs one elevation prompt, which a home tree does not have.
          Leave the scope at "user"; a package that only ships a machine wide installer belongs in a system tree, which cannot apply yet.''
      else
        lib.optional (items != [ ]) {
          name = "winget";
          # Packages before everything else: the files, registry values and
          # settings of the other batches routinely point at the programs this
          # installs.
          before = [
            "herdr-app"
            "files"
            "fonts"
            "registry"
          ];
          items = items;
        };
  };
}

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

  # A machine wide install is handed to PowerShell as one command line
  # (see runner.sh), so an id or a source name must survive being joined with
  # spaces and parsed by Windows. Anything outside this set is rejected here
  # rather than quoted there.
  plain = "[A-Za-z0-9._+@-]+";

  unsafeIds = lib.filter (id: builtins.match plain id == null) (lib.attrNames packages);

  unsafeSources = lib.filter (
    id: packages.${id}.source != null && builtins.match plain packages.${id}.source == null
  ) (lib.attrNames packages);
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

    powershell = mkOption {
      type = types.str;
      default = "${cfg.system32}/WindowsPowerShell/v1.0/powershell.exe";
      description = ''
        `powershell.exe` as a WSL path. Only used to elevate a machine wide
        install: `Start-Process -Verb RunAs` is the one thing that can raise a
        UAC prompt from here.
      '';
    };

    timeout = mkOption {
      type = types.ints.positive;
      default = 900;
      description = ''
        Seconds one `winget install` or `winget uninstall` may take before it is
        killed. An installer that waits for input can otherwise hang the whole
        apply. A machine wide install also waits for a human to answer the UAC
        prompt, so it shares this budget.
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
              type = types.nullOr (
                types.enum [
                  "user"
                  "machine"
                ]
              );
              default = null;
              description = ''
                Install scope. `null` — the default — passes no `--scope` at
                all, so the package's own installer decides which hive it
                writes, and an installer that needs administrator rights raises
                its own UAC prompt.

                `machine` passes `--scope machine` and additionally starts that
                one package through PowerShell's `Start-Process -Verb RunAs`:
                one UAC prompt per package, answered before winget starts.
                `user` passes `--scope user` and never elevates. `plan` and
                `check` never prompt.

                Leave it at `null` unless a package has to land in a specific
                hive. `--scope` is a requirement to winget, not a preference:
                only installers whose manifest declares that same scope stay
                applicable, and a manifest that declares none (many `inno` and
                `exe` packages, `wez.wezterm` for instance) matches neither
                value and fails with `NO_APPLICABLE_INSTALLER` — reported as
                `exit 16`, the low byte of `0x8A150010`.

                The read-back cannot tell the scopes apart — `winget export`
                lists installed packages, not their scope — so a package
                already installed for the user satisfies a `machine`
                requirement, and nothing ever verifies that an install landed
                in the hive `scope` asked for. A package recorded as `machine`
                in the journal is uninstalled with `--scope machine` and
                elevates again; anything else is uninstalled without `--scope`,
                so a package winget attributes to neither scope is still found.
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
          "Microsoft.VCRedist.2015+.x64".scope = "machine";
        }
      '';
      description = ''
        Packages to install on the Windows side. The attribute name is the
        winget package id and is matched exactly, so it must be spelled as the
        manifest spells it.

        Whatever version winget installs is left alone afterwards: a package
        that updates itself is still "installed", and `--no-upgrade` means
        applying twice does not reinstall it. Removing a package from this
        attribute set uninstalls it, but only when the journal proves this tree
        installed it.
      '';
    };
  };

  config = {
    _resourceBatches =
      if treeType != "home" && packages != { } then
        throw "nix-windows: winget only exists in windowsHomeConfigurations; packages are installed into a Windows user's profile"
      else if packages != { } && builtins.isNull cfg.winget.executable then
        throw "nix-windows: winget.executable is null, so a winget package cannot be installed"
      else if unsafeIds != [ ] then
        throw ''
          nix-windows: winget package id(s) ${lib.concatStringsSep ", " unsafeIds} contain a character outside ${plain}.
          A machine wide install reaches winget through a Windows command line, so ids have to stay plain.''
      else if unsafeSources != [ ] then
        throw ''
          nix-windows: the winget source of ${lib.concatStringsSep ", " unsafeSources} contains a character outside ${plain}.
          A machine wide install reaches winget through a Windows command line, so a source name has to stay plain.''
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

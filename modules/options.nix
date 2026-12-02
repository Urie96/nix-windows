{ lib, config, name, treeType, flakeRev, ... }:
let
  inherit (lib) mkOption types;

  isHome = treeType == "home";
  parts = lib.splitString "@" name;

  # "<windows user>@<host>" carries the Windows user name; a system tree name
  # is just a name. Both are checked here so a typo fails at evaluation time
  # instead of writing into the wrong directory.
  userFromName =
    if !isHome then
      null
    else if lib.length parts == 2 && lib.all (p: p != "") parts then
      lib.head parts
    else
      throw "nix-windows: home tree names must look like \"<windows user>@<host>\", got \"${name}\"";

  # One resource. `kind` decides which fields are meaningful; the remaining
  # ones stay null and are validated away in modules/activation.nix.
  itemType = types.submodule {
    options = {
      kind = mkOption {
        type = types.enum [
          "file"
          "registry"
          "script"
          "winget"
        ];
        description = "What this resource is.";
      };

      key = mkOption {
        type = types.str;
        description = ''
          Stable identity of the resource, also used for the journal and for
          every line of human readable output (for example
          "file:.config/nix-windows/demo.txt").
        '';
      };

      target = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "WSL path of the file to write (kind = file).";
      };

      source = mkOption {
        type = types.nullOr (types.either types.path types.str);
        default = null;
        description = "Store path the file content comes from (kind = file).";
      };

      onChange = mkOption {
        type = types.nullOr (types.either types.path types.package);
        default = null;
        description = ''
          Executable to run after this file was written (kind = file). It runs
          only when the file actually changed, never when it was already in
          place, and never from `plan` or `check`. The target path is passed as
          the first argument and `$windows_home` is in the environment.

          There is no read-back for it: nothing can tell a later `check` that
          the hook did not run, and a hook that fails is not retried by the next
          `apply` (the file is in place, so no change fires it again). Keep it
          idempotent, and pair it with a `script` resource that has a `probe`
          when the effect has to be re-established on its own.
        '';
      };

      regKey = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Full registry key, for example
          "HKCU\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts"
          (kind = registry).
        '';
      };

      regName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Registry value name (kind = registry).";
      };

      regType = mkOption {
        type = types.nullOr (
          types.enum [
            "REG_SZ"
            "REG_DWORD"
            "REG_EXPAND_SZ"
          ]
        );
        default = null;
        description = "Registry value type (kind = registry).";
      };

      regValue = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Registry value in the form `reg.exe` prints it back: strings as-is,
          REG_DWORD as "0x..." (kind = registry).
        '';
      };

      probe = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Single-line shell snippet that exits 0 when the resource is in place
          (kind = script). It runs with `$windows_home` set. Empty means
          "cannot be read back": plan reports it as unknown and apply runs the
          script every time. Multi-line snippets are rejected, because the
          resource list is one line per resource.
        '';
      };

      script = mkOption {
        type = types.nullOr (types.either types.path types.str);
        default = null;
        description = "Store path of an executable to run (kind = script).";
      };

      packageId = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Package id as winget knows it, matched exactly, for example
          "7zip.7zip" (kind = winget).
        '';
      };

      packageSource = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Winget source name (kind = winget). Empty means the machine's own
          default source, which is also what a plain `winget install` does.
        '';
      };

      packageScope = mkOption {
        type = types.nullOr (
          types.enum [
            "user"
            "machine"
          ]
        );
        default = null;
        description = ''
          Install scope (kind = winget). Empty (the default) passes no
          `--scope` at all, so the installer decides; `machine` also raises one
          UAC prompt during apply. The read-back cannot tell the two scopes
          apart, since `winget export` lists packages, not their scope.
        '';
      };
    };
  };
in
{
  options = {
    treeName = mkOption {
      type = types.str;
      default = name;
      readOnly = true;
      description = "Name of this tree, as keyed in the flake output.";
    };

    treeType = mkOption {
      type = types.enum [
        "home"
        "system"
      ];
      default = treeType;
      readOnly = true;
      description = ''
        "home" for `windowsHomeConfigurations` (HKCU, per user), "system" for
        `windowsConfigurations` (HKLM, machine wide).
      '';
    };

    flakeRev = mkOption {
      type = types.str;
      default = flakeRev;
      readOnly = true;
      description = "Revision of the calling flake, recorded in the journal.";
    };

    user = mkOption {
      type = types.nullOr types.str;
      default = userFromName;
      description = ''
        Windows user name. Defaults to the part before "@" of the tree name,
        which is why the tree name is the single source of truth for identity.
      '';
    };

    home.drive = mkOption {
      type = types.str;
      default = "c";
      example = "d";
      description = ''
        Drive letter of the Windows system drive (lowercase, without ":"). Only
        needed here: the WSL mount path and the Windows style path written into
        the registry are both derived from it.
      '';
    };

    home.directory = mkOption {
      type = types.nullOr types.str;
      default =
        let
          user = config.user;
        in
        if user == null then null else "/mnt/${config.home.drive}/Users/${user}";
      description = ''
        `%USERPROFILE%` as a WSL path. Derived from `user` and
        `home.drive` by default; set it when the Windows profile does
        not live in the usual place.
      '';
    };

    localAppData = mkOption {
      type = types.str;
      default = "${toString config.home.directory}/AppData/Local";
      description = "`%LOCALAPPDATA%` as a WSL path (home trees only).";
    };

    programData = mkOption {
      type = types.str;
      default = "/mnt/${config.home.drive}/ProgramData";
      description = "`%ProgramData%` as a WSL path (used by system trees).";
    };

    system32 = mkOption {
      type = types.str;
      default = "/mnt/${config.home.drive}/Windows/System32";
      description = ''
        `%SystemRoot%\System32` as a WSL path. `reg.exe` and `powershell.exe`
        are looked up here, because WSL does not put Windows binaries on PATH
        for non-interactive shells.
      '';
    };

    # Collects the resources every module contributes, together with the batch
    # they belong to and the ordering constraints between batches.
    _resourceBatches = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            name = mkOption {
              type = types.str;
              description = "Batch name, used by `after` / `before`.";
            };
            after = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Run this batch after those batches (unknown names are ignored).";
            };
            before = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Run this batch before those batches (unknown names are ignored).";
            };
            items = mkOption {
              type = types.listOf itemType;
              default = [ ];
              description = "Resources of this batch, applied in list order.";
            };
          };
        }
      );
      default = [ ];
      internal = true;
      description = "Resources contributed by the modules of this tree.";
    };
  };
}

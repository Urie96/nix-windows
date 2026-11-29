{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.windows;
  app = cfg.herdrApp;

  jsonFormat = pkgs.formats.json { };

  exeName = "herdr-app.exe";

  # The upstream installer is the only networked step in this whole tree. It
  # has no read-back of its own, so the resource carries a probe: the presence
  # of the executable is what "installed" means, and that is also all that
  # `check` can verify (the version it installs is unknown to us).
  installer = pkgs.writeShellScript "herdr-app-install.sh" ''
    exec powershell.exe -NoProfile -c "irm https://releases.herdr.dev/app/install.ps1 | iex"
  '';

  installItem = {
    kind = "script";
    key = "script:herdr-app-install";
    probe = ''test -e "$windows_home/AppData/Local/Programs/herdr-app/${exeName}"'';
    script = installer;
  };
in
{
  options.windows.herdrApp = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Install herdr-app for the Windows user when it is missing, and keep its
        settings, themes and key bindings in sync with the options below.
      '';
    };

    settings = mkOption {
      type = types.attrsOf types.anything;
      default = { };
      example = lib.literalExpression ''
        {
          appearance = "dark";
          theme = "catppuccin-mocha";
          telemetry = false;
        }
      '';
      description = ''
        Written to `%USERPROFILE%\.config\herdr-app\settings.json` (an empty
        attribute set writes no file at all). This is authoritative: whatever
        is changed in the application's own settings dialog is overwritten on
        the next apply.
      '';
    };

    keys = mkOption {
      type = types.attrsOf (types.attrsOf types.anything);
      default = { };
      example = lib.literalExpression ''
        {
          global = { "cmd-shift-t" = "tab.new"; };
          terminal = { "cmd-shift-c" = "terminal.copy"; };
        }
      '';
      description = ''
        Written to `%USERPROFILE%\.config\herdr-app\keys.json` (an empty
        attribute set writes no file at all). Sections are `global`,
        `layout:<name>`, `terminal` and `mod:<name>`, most specific wins.
        Values are commands (`name` or `name:value`), `send:<text>`,
        `<mod>.<command>`, `terminal`, or `{ command = ...; args = ...; }`.

        Modifiers are `ctrl-`, `alt-`, `shift-` and `cmd-`; `cmd-` is the
        platform key, which is the Windows key here. This is authoritative:
        bindings changed in the application are overwritten on the next apply.
      '';
    };

    themes = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = lib.literalExpression ''
        {
          catppuccin-mocha = ./themes/catppuccin-mocha.json;
        }
      '';
      description = ''
        Theme files written to `%USERPROFILE%\.config\herdr-app\themes\<name>.json`.
        Only the themes listed here are managed; the ones shipped upstream are
        left alone.
      '';
    };
  };

  config = lib.mkIf app.enable {
    windows.home.file =
      lib.mapAttrs' (
        name: path: lib.nameValuePair ".config/herdr-app/themes/${name}.json" { source = path; }
      ) app.themes
      // lib.optionalAttrs (app.settings != { }) {
        ".config/herdr-app/settings.json".source = jsonFormat.generate "herdr-app-settings.json" app.settings;
      }
      // lib.optionalAttrs (app.keys != { }) {
        ".config/herdr-app/keys.json".source = jsonFormat.generate "herdr-app-keys.json" app.keys;
      };

    windows.__resourceBatches = [
      {
        name = "herdr-app";
        items = [
          (if cfg.treeType == "home" then
            installItem
          else
            throw "nix-windows: windows.herdrApp is a per-user application and only exists in windowsHomeConfigurations")
        ];
      }
    ];
  };
}

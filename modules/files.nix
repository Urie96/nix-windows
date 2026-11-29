{
  config,
  lib,
  pkgs,
  treeType,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config;

  sanitize = lib.replaceStrings [ "/" "\\" " " ] [ "-" "-" "-" ];

  entry =
    relPath: value:
    let
      source =
        if value.source == null && value.text == null then
          throw "nix-windows: home.file.\"${relPath}\" needs either `source` or `text`"
        else if value.source != null && value.text != null then
          throw "nix-windows: home.file.\"${relPath}\" sets both `source` and `text`"
        else if value.source != null then
          value.source
        else
          pkgs.writeText "nix-windows-file-${sanitize relPath}" value.text;
    in
    {
      kind = "file";
      key = "file:${relPath}";
      target = "${cfg.home.directory}/${relPath}";
      inherit source;
      inherit (value) onChange;
    };

  items =
    if treeType != "home" && cfg.home.file != { } then
      throw "nix-windows: home.file only exists in windowsHomeConfigurations; a system tree has no Windows home directory to write into"
    else
      lib.mapAttrsToList entry cfg.home.file;
in
{
  options.home.file = mkOption {
    type = types.attrsOf (
      types.submodule {
        options = {
          source = mkOption {
            type = types.nullOr types.path;
            default = null;
            description = "File to copy, relative to the Windows home directory being its target.";
          };

          onChange = mkOption {
            type = types.nullOr (types.either types.path types.package);
            default = null;
            description = ''
              Executable to run right after this file was written, and only
              then: an `apply` that finds the content already in place does not
              run it, and neither `plan` nor `check` ever do. Handy for the
              half of a change that is not a file -- restarting the program
              that reads it, for example.

              The target path is passed as the first argument and
              `$windows_home` is in the environment. Nothing can read the hook
              back, so a failing hook is reported but never retried; keep it
              idempotent.
            '';
          };

          text = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Content of the file (written to the store first).";
          };
        };
      }
    );
    default = { };
    example = lib.literalExpression ''
      {
        ".config/nix-windows/demo.txt".text = "hello\n";
        ".gitconfig".source = ./gitconfig;
      }
    '';
    description = ''
      Files to copy into the Windows home directory. The attribute name is the
      path relative to `home.directory` and may contain "/" to create
      subdirectories.

      Every entry becomes one `file` resource: the copy is skipped when the
      content already compares equal, so running apply twice is a no-op.
    '';
  };

  config = {
    _resourceBatches = lib.optional (items != [ ]) {
      name = "files";
      # herdr-app writes its settings into .config/herdr-app, so its installer
      # (the "herdr-app" batch) goes first.
      after = [ "herdr-app" ];
      items = items;
    };
  };
}

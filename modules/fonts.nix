{
  config,
  lib,
  treeType,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.windows;

  fontRegistryKey = "HKCU\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts";
  fontDir = "${cfg.localAppData}/Microsoft/Windows/Fonts";

  files = map toString cfg.fonts.files;

  baseOf = file: baseNameOf file;

  suffixOf = file: lib.last (lib.splitString "." (baseOf file));

  stemOf = file: lib.removeSuffix ".${suffixOf file}" (baseOf file);

  # Registry values must be Windows style paths; the WSL path of the Windows
  # home directory is the only thing we know, so the drive letter is what
  # turns one into the other. No `wslpath` at runtime: the conversion is
  # decided at evaluation time, like every other path in this repo.
  toWindowsPath =
    path:
    let
      prefix = "/mnt/${cfg.home.drive}/";
    in
    if lib.hasPrefix prefix path then
      "${lib.toUpper cfg.home.drive}:\\" + lib.replaceStrings [ "/" ] [ "\\" ] (lib.removePrefix prefix path)
    else
      throw "nix-windows: cannot express ${path} as a Windows path (expected it below ${prefix})";

  fontType = file: if lib.toLower (suffixOf file) == "otf" then "OpenType" else "TrueType";

  invalidType = lib.filter (f: !(lib.elem (lib.toLower (suffixOf f)) [ "ttf" "otf" ])) files;

  duplicates = lib.filter (f: lib.count (g: baseOf g == baseOf f) files > 1) files;

  fileItem = file: {
    kind = "file";
    key = "font:${baseOf file}";
    target = "${fontDir}/${baseOf file}";
    source = file;
  };

  registryItem = file: {
    kind = "registry";
    key = "font-registry:${baseOf file}";
    regKey = fontRegistryKey;
    regName = "${stemOf file} (${fontType file})";
    regType = "REG_SZ";
    regValue = toWindowsPath "${fontDir}/${baseOf file}";
  };
in
{
  options.windows.fonts.files = mkOption {
    type = types.listOf (types.either types.path types.str);
    default = [ ];
    example = lib.literalExpression ''
      [
        "''${pkgs.maple-mono.NF-CN-unhinted}/share/fonts/truetype/MapleMono-NF-CN-Regular.ttf"
      ]
    '';
    description = ''
      Font files to install for the current Windows user. List every file
      explicitly: there is no wildcard matching, so a font package update can
      never silently add or drop a file.

      Each file becomes two resources: the copy into
      `%LOCALAPPDATA%\Microsoft\Windows\Fonts` and the matching value under
      `HKCU\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts`. Installing for
      one user needs no administrator rights.

      Only `.ttf` and `.otf` are supported; file names must be unique, since
      they are also the registry value names.
    '';
  };

  config = {
    windows.__resourceBatches =
      if treeType != "home" && files != [ ] then
        throw "nix-windows: windows.fonts only exists in windowsHomeConfigurations; fonts are installed per Windows user"
      else if invalidType != [ ] then
        throw "nix-windows: unsupported font file(s): ${lib.concatStringsSep ", " invalidType} (only .ttf and .otf)"
      else if duplicates != [ ] then
        throw "nix-windows: font file names must be unique: ${lib.concatStringsSep ", " (map baseOf duplicates)}"
      else
        lib.optional (files != [ ]) {
          name = "fonts";
          after = [ "files" ];
          # Files first, then their registry values: a value pointing at a
          # file that failed to copy would be worse than no value at all.
          items = map fileItem files ++ map registryItem files;
        };
  };
}

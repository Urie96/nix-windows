{
  config,
  lib,
  treeType,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.windows;

  # HKCU for a per-user tree, HKLM for a machine wide one. Mixing them is the
  # classic mistake, so it is rejected at evaluation time with a message that
  # names the output the key belongs to.
  allowedHives =
    if treeType == "home" then
      [
        "HKCU"
        "HKEY_CURRENT_USER"
      ]
    else
      [
        "HKLM"
        "HKEY_LOCAL_MACHINE"
      ];

  otherOutput = if treeType == "home" then "windowsConfigurations" else "windowsHomeConfigurations";

  hiveOf = key: lib.head (lib.splitString "\\" key);

  # The value is stored in the exact form `reg query` prints it back, because
  # that is what the runner compares against: strings as-is, REG_DWORD as
  # "0x...".
  valueFields =
    key: name: value:
    if builtins.isInt value then
      {
        regType = "REG_DWORD";
        regValue = "0x${lib.toLower (lib.toHexString value)}";
      }
    else if builtins.isString value then
      {
        regType = "REG_SZ";
        regValue = value;
      }
    else if builtins.isAttrs value && value ? expand then
      {
        regType = "REG_EXPAND_SZ";
        regValue = value.expand;
      }
    else
      throw ''
        nix-windows: windows.registry."${key}"."${name}" has an unsupported value.
        Use a string (REG_SZ), an integer (REG_DWORD) or { expand = "..."; }
        (REG_EXPAND_SZ). Other registry types are not supported yet.'';

  entry =
    key: name: value:
    {
      kind = "registry";
      key = "registry:${key}\\${name}";
      regKey = key;
      regName = name;
    }
    // valueFields key name value;

  items = lib.concatMap (
    key:
    if !(lib.elem (hiveOf key) allowedHives) then
      throw "nix-windows: windows.registry.\"${key}\" belongs in ${otherOutput}: this tree only manages ${lib.concatStringsSep " / " allowedHives}"
    else
      lib.mapAttrsToList (entry key) cfg.registry.${key}
  ) (lib.attrNames cfg.registry);
in
{
  options.windows.registry = mkOption {
    type = types.attrsOf (types.attrsOf types.raw);
    default = { };
    example = lib.literalExpression ''
      {
        "HKCU\\SOFTWARE\\nix-windows-demo" = {
          "SomeString" = "value";
          "SomeDword" = 1;
          "SomePath" = { expand = "%USERPROFILE%\\demo"; };
        };
      }
    '';
    description = ''
      Registry values to manage: attribute name = full key, second attribute
      name = value name.

      The value must be a string (REG_SZ), an integer (REG_DWORD, written as
      hex) or `{ expand = "..."; }` (REG_EXPAND_SZ). Missing values are
      created, differing ones are rewritten, and values that disappear from
      the configuration are deleted — but only the ones this tree recorded in
      its journal, never anything else.
    '';
  };

  config = {
    windows.__resourceBatches = lib.optional (items != [ ]) {
      name = "registry";
      after = [ "files" ];
      items = items;
    };
  };
}
